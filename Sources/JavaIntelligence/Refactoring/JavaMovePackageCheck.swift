import Foundation

/// What moving a top-level type to another package needs so the program still compiles and means the same:
/// imports for the moved file and its users, or the reason it can't move.
struct JavaMovePackageCheck {
    struct Refusal: Error {
        let reason: String
    }

    let environment: JavaReferenceEnvironment
    let candidates: any JavaUsageCandidateSource
    let roots: [URL]
    let moved: JavaClassStub
    let declaringURL: URL
    let declaringText: String
    let newPackage: String

    private let tree: JavaSyntaxTree
    private let fileStubs: JavaSourceFileStubs
    private let imports: JavaImportList
    private let names: Set<String>

    private var index: JavaIndex { environment.index }
    private var oldPackage: String { moved.packageName }
    private var movedTypes: Set<String> { Set(fileStubs.classes.map(\.qualifiedName)) }

    init?(
        environment: JavaReferenceEnvironment, candidates: any JavaUsageCandidateSource, roots: [URL],
        moved: JavaClassStub, declaringURL: URL, declaringText: String, newPackage: String
    ) {
        guard let tree = JavaSyntaxParser().parse(declaringText) else {
            return nil
        }
        self.environment = environment
        self.candidates = candidates
        self.roots = roots
        self.moved = moved
        self.declaringURL = declaringURL
        self.declaringText = declaringText
        self.newPackage = newPackage
        self.tree = tree
        fileStubs = JavaSourceStubBuilder.build(tree: tree, url: declaringURL)
        imports = JavaImportList(tree: tree)
        names = JavaUnusedImports.referencedSimpleNames(in: tree)
    }

    // MARK: - The moved file

    /// The imports the moved file needs in its new package.
    func importsForMovedFile() async throws -> [String] {
        guard declaringURL.deletingPathExtension().lastPathComponent == moved.simpleName else {
            let file = declaringURL.lastPathComponent
            throw Refusal(reason: "\(moved.simpleName) shares \(file) with another type; move that type, or give it its own file first.")
        }
        try await checkSecondaryTypes()
        let declared = Set(fileStubs.classes.map(\.simpleName))
        let single = Set(imports.entries.filter { !$0.isStatic && !$0.isOnDemand }.map { lastComponent($0.qualifiedName) })
        var needed: [String] = []
        for name in names.sorted() where !declared.contains(name) && !single.contains(name) {
            if let sibling = await index.classStub(qualifiedName: qualify(oldPackage, name)) {
                guard sibling.modifiers.contains(.publicFlag), !oldPackage.isEmpty else {
                    throw Refusal(reason: "\(moved.simpleName) uses \(name), which the new package couldn't see.")
                }
                needed.append(sibling.qualifiedName)
            } else if await index.classStub(qualifiedName: qualify(newPackage, name)) != nil,
                      let current = await onDemandMeaning(of: name, in: imports, excluding: newPackage) {
                needed.append(current)
            }
        }
        try await checkPackageAccessUsedByMovedFile()
        return needed
    }

    private func checkSecondaryTypes() async throws {
        for other in fileStubs.classes where other.outerQualifiedName == nil && other.qualifiedName != moved.qualifiedName {
            let usages = await JavaUsageSearch.collect(
                .type(qualifiedName: other.qualifiedName), candidates: candidates, roots: roots,
                environment: environment, includeDeclarations: false
            )
            if let outside = usages.first(where: { !isMovedFile($0.url) }) {
                let file = declaringURL.lastPathComponent
                throw Refusal(reason: "\(other.simpleName) would move with \(file), but \(outside.url.lastPathComponent) uses it.")
            }
        }
    }

    /// Package-private members of the old package that the moved code reads, calls or overrides.
    private func checkPackageAccessUsedByMovedFile() async throws {
        var targets: [JavaSymbolID: String] = [:]
        let superclasses = await superclasses(of: fileStubs.classes)
        for other in await index.classes(inPackage: oldPackage) where !movedTypes.contains(other.qualifiedName) {
            let inherited = superclasses.contains(other.qualifiedName)
            for (id, name) in packageScopedMembers(of: other, includingProtected: !inherited) where names.contains(name) {
                targets[id] = "\(other.simpleName).\(name)"
            }
            guard inherited else { continue }
            let declared = Set(fileStubs.classes.flatMap(\.methods).filter { !$0.modifiers.contains(.staticFlag) }.map(\.name))
            if let method = other.methods.first(where: { isPackagePrivate($0.modifiers) && declared.contains($0.name) && !$0.isConstructor }) {
                let overridden = "\(other.simpleName).\(method.name)"
                throw Refusal(reason: "\(moved.simpleName) overrides \(overridden), which is package-private; the move would stop that.")
            }
        }
        let found = await JavaFileUsageResolver.usages(
            of: Array(targets.keys), source: declaringText, url: declaringURL, environment: environment
        )
        if let used = found.first(where: { !$0.value.isEmpty }) {
            throw Refusal(reason: "\(moved.simpleName) uses \(targets[used.key] ?? used.key.simpleName), which is package-private in \(oldPackage).")
        }
    }

    // MARK: - Users

    /// Fails when code outside the moved file would lose access to it, or a name there would change meaning.
    func checkUsers(_ usages: [JavaUsage]) async throws {
        if !moved.modifiers.contains(.publicFlag) {
            for usage in usages where !isMovedFile(usage.url) {
                guard await package(of: usage.url) != newPackage else { continue }
                throw Refusal(reason: "\(moved.simpleName) is package-private, so \(usage.url.lastPathComponent) couldn't use it any more.")
            }
        }
        try await checkPackageAccessLostByUsers()
        try await checkNameCapture(usages)
    }

    private func checkPackageAccessLostByUsers() async throws {
        let targets = movedPackageScopedMembers()
        try await checkOverrides(of: targets)
        guard !targets.isEmpty else {
            return
        }
        var files: Set<URL> = []
        for name in Set(targets.keys.map(\.simpleName)) {
            files.formUnion(await candidates.candidateFiles(containing: name, in: roots).map(\.standardizedFileURL))
        }
        for file in files.sorted(by: { $0.path < $1.path }) where !isMovedFile(file) {
            guard let text = await environment.text(of: file), await package(of: file) == oldPackage else {
                continue
            }
            let found = await JavaFileUsageResolver.usages(of: Array(targets.keys), source: text, url: file, environment: environment)
            if let used = found.first(where: { !$0.value.isEmpty }) {
                let member = targets[used.key] ?? used.key.simpleName
                throw Refusal(reason: "\(file.lastPathComponent) uses \(member), which is package-private and wouldn't be visible there.")
            }
        }
    }

    /// Nested types and members of the moved file that only its package can see, with a name to report.
    private func movedPackageScopedMembers() -> [JavaSymbolID: String] {
        var targets: [JavaSymbolID: String] = [:]
        for type in fileStubs.classes {
            if type.outerQualifiedName != nil, isPackagePrivate(type.modifiers) {
                targets[.type(qualifiedName: type.qualifiedName)] = type.simpleName
            }
            for (id, name) in packageScopedMembers(of: type, includingProtected: true) {
                targets[id] = "\(type.simpleName).\(name)"
            }
        }
        return targets
    }

    /// A subclass left behind would stop overriding a package-private method.
    private func checkOverrides(of targets: [JavaSymbolID: String]) async throws {
        for (id, description) in targets {
            guard case .method = id else {
                continue
            }
            for member in await JavaMethodFamily.symbolIDs(of: id, index: index) {
                guard case .method(let owner, _, _) = member, !movedTypes.contains(owner) else {
                    continue
                }
                throw Refusal(reason: "\(owner) overrides \(description), which is package-private; the move would stop that.")
            }
        }
    }

    /// Files of the new package (or importing all of it) that already mean something else by the type's name.
    private func checkNameCapture(_ usages: [JavaUsage]) async throws {
        let users = Set(usages.map { $0.url.standardizedFileURL })
        let name = moved.simpleName
        for file in await candidates.candidateFiles(containing: name, in: roots).map(\.standardizedFileURL)
        where !users.contains(file) && !isMovedFile(file) {
            guard let text = await environment.text(of: file), let parsed = JavaSyntaxParser().parse(text) else { continue }
            let list = JavaImportList(tree: parsed)
            let importsNewPackage = list.entries.contains { $0.isOnDemand && !$0.isStatic && $0.qualifiedName == newPackage }
            guard list.packageName == newPackage || importsNewPackage,
                  !list.entries.contains(where: { !$0.isOnDemand && !$0.isStatic && lastComponent($0.qualifiedName) == name }),
                  JavaUnusedImports.referencedSimpleNames(in: parsed).contains(name),
                  let current = await onDemandMeaning(of: name, in: list, excluding: newPackage) else { continue }
            let clash = "\(file.lastPathComponent) uses \(current) as \(name)"
            throw Refusal(reason: "\(clash); after the move that name would be ambiguous or mean the moved type.")
        }
    }

    /// The files whose unqualified references need `import newPackage.Name;` after the move.
    func usersNeedingImport(_ usages: [JavaUsage]) async throws -> [URL] {
        var result: [URL] = []
        let byFile = Dictionary(grouping: usages.filter { !isMovedFile($0.url) }) { $0.url.standardizedFileURL }
        for (file, found) in byFile {
            guard let text = await environment.text(of: file), let parsed = JavaSyntaxParser().parse(text) else { continue }
            let list = JavaImportList(tree: parsed)
            let imported = list.entries.contains { !$0.isOnDemand && !$0.isStatic && $0.qualifiedName == moved.qualifiedName }
            let bytes = Array(text.utf8)
            let unqualified = found.contains { usage in
                usage.kind != .import && usage.kind != .declaration
                    && !(usage.byteRange.lowerBound > 0 && bytes[usage.byteRange.lowerBound - 1] == UInt8(ascii: "."))
            }
            guard !imported, unqualified, list.packageName != newPackage else { continue }
            guard !newPackage.isEmpty else {
                throw Refusal(reason: "\(file.lastPathComponent) couldn't import a class from the default package.")
            }
            result.append(file)
        }
        return result.sorted { $0.path < $1.path }
    }

    // MARK: - Helpers

    private func isMovedFile(_ url: URL) -> Bool {
        url.standardizedFileURL.path == declaringURL.standardizedFileURL.path
    }

    private func qualify(_ package: String, _ name: String) -> String {
        package.isEmpty ? name : "\(package).\(name)"
    }

    private func lastComponent(_ name: String) -> String {
        String(name.split(separator: ".").last ?? "")
    }

    private func isPackagePrivate(_ modifiers: JavaModifiers) -> Bool {
        modifiers.isDisjoint(with: [.publicFlag, .privateFlag, .protectedFlag])
    }

    private func packageScopedMembers(of type: JavaClassStub, includingProtected: Bool) -> [(JavaSymbolID, String)] {
        // Interface members are public unless private.
        guard type.kind != .interfaceKind, type.kind != .annotationKind else {
            return []
        }
        func scoped(_ modifiers: JavaModifiers) -> Bool {
            isPackagePrivate(modifiers) || includingProtected && modifiers.contains(.protectedFlag)
        }
        var result: [(JavaSymbolID, String)] = []
        for method in type.methods where scoped(method.modifiers) {
            let keys = JavaTypeKeys.keys(of: method)
            if method.isConstructor {
                result.append((.constructor(declaringClass: type.qualifiedName, parameterKeys: keys), type.simpleName))
            } else {
                result.append((.method(declaringClass: type.qualifiedName, name: method.name, parameterKeys: keys), method.name))
            }
        }
        for field in type.fields where scoped(field.modifiers) && !field.modifiers.contains(.enumConstant) {
            result.append((.field(declaringClass: type.qualifiedName, name: field.name), field.name))
        }
        return result
    }

    private func superclasses(of types: [JavaClassStub]) async -> Set<String> {
        var result: Set<String> = []
        for type in types {
            for supertype in await JavaMemberLookup.supertypeClosure(of: type.qualifiedName, index: index)
            where supertype != type.qualifiedName {
                result.insert(supertype)
            }
        }
        return result
    }

    /// The class `name` means through `java.lang` or an on-demand import of a package other than `excluded`.
    private func onDemandMeaning(of name: String, in list: JavaImportList, excluding excluded: String) async -> String? {
        let packages = ["java.lang"] + list.entries.filter { $0.isOnDemand && !$0.isStatic }.map(\.qualifiedName)
        for package in packages where package != excluded {
            let candidate = qualify(package, name)
            if await index.classStub(qualifiedName: candidate) != nil {
                return candidate
            }
        }
        return nil
    }

    private func package(of file: URL) async -> String? {
        guard let text = await environment.text(of: file), let parsed = JavaSyntaxParser().parse(text) else {
            return nil
        }
        return JavaImportList(tree: parsed).packageName
    }
}
