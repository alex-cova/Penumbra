import EditorIntelligence
import Foundation

/// Rename plans for methods, fields, enum constants and record components.
extension JavaRenameProvider {
    // MARK: - Methods

    /// Renames every declaration in the method's override family plus all its usages. A family that
    /// reaches a library (JAR/JDK) or generated declaration is blocked: the library method's name
    /// is not ours to change. Overloads are separated by the parameter keys of the symbol ID.
    func methodPlan(
        _ id: JavaSymbolID, newName: String, context: NavigationContext, environment: JavaReferenceEnvironment
    ) async -> RenamePlan {
        guard case .method(let declaringClass, let name, let keys) = id else { return RenamePlan() }
        let index = self.index
        let members = await scoped(environment, context) { await JavaMethodFamily.members(of: id, index: index) }
        if members.isEmpty {
            return RenamePlan(blockingError: "\(name) could not be found in the project index.")
        }
        if let problem = unchangeable(members, name: name, declaringClass: declaringClass) {
            return RenamePlan(blockingError: problem)
        }
        let declaringFiles = members.compactMap(Self.sourceFile)
        var plan = RenamePlan(warnings: await duplicateWarnings(members, newName: newName, keys: keys))

        var targets = [id]
        for member in members {
            let memberID = JavaSymbolID.method(
                declaringClass: member.declaringClass, name: name, parameterKeys: JavaTypeKeys.keys(of: member.method)
            )
            if !targets.contains(memberID) { targets.append(memberID) }
        }
        let isStatic = members.contains { $0.method.modifiers.contains(.staticFlag) }
        let implementations = JavaImplementationSites(environment: environment, candidates: candidates, roots: roots)
        let overrides = await implementations.overrides(of: members, name: name)
        let found = await collectEntries(
            targets, oldName: name, newName: newName, declaringFiles: declaringFiles,
            staticImportOwners: isStatic ? members.map(\.declaringClass) : [],
            anonymous: overrides, context: context, environment: environment
        )
        plan.entries = found.entries
        plan.blockingError = await methodConflict(
            members, oldName: name, newName: newName, usages: found.usages, environment: environment
        )
        finish(&plan)
        return plan
    }

    /// Why a member of the family can't be edited.
    private func unchangeable(_ members: [JavaMethodFamilyMember], name: String, declaringClass: String) -> String? {
        for member in members {
            let isOwn = member.declaringClass == declaringClass
            guard let file = Self.sourceFile(member) else {
                return isOwn
                    ? "\(name) is declared in a library and cannot be renamed."
                    : "\(name) overrides a library method (\(member.declaringClass)): cannot rename."
            }
            if isReadOnly(file) {
                return isOwn
                    ? "\(name) is declared in generated code and cannot be renamed."
                    : "\(name) overrides a method in generated code (\(member.declaringClass)): cannot rename."
            }
        }
        return nil
    }

    private static func sourceFile(_ member: JavaMethodFamilyMember) -> URL? {
        guard case .source(let file, _)? = member.origin else {
            return nil
        }
        return file.standardizedFileURL
    }

    /// The same signature already declared in a family class or above it: the rename won't compile.
    private func duplicateWarnings(_ members: [JavaMethodFamilyMember], newName: String, keys: [String]) async -> [String] {
        var classes = Set<String>()
        for member in members {
            classes.formUnion(await JavaMemberLookup.supertypeClosure(of: member.declaringClass, index: index))
            classes.insert(member.declaringClass)
        }
        for cls in classes.sorted() {
            let stub = await index.classStub(qualifiedName: cls)
            let declares = stub?.methods.contains { method in
                !method.isConstructor && method.name == newName && JavaTypeKeys.keys(of: method) == keys
            }
            if declares == true {
                return ["\(cls) already declares \(newName)(\(keys.joined(separator: ", ")))."]
            }
        }
        return []
    }

    // MARK: - Fields

    func fieldPlan(
        _ id: JavaSymbolID, newName: String, context: NavigationContext, environment: JavaReferenceEnvironment
    ) async -> RenamePlan {
        guard case .field(let declaringClass, let name) = id else { return RenamePlan() }
        let index = self.index
        guard let stub = await index.classStub(qualifiedName: declaringClass) else {
            return RenamePlan(blockingError: "\(name) could not be found in the project index.")
        }
        guard case .source(let file, _) = stub.origin else {
            return RenamePlan(blockingError: "\(name) is declared in a library and cannot be renamed.")
        }
        if isReadOnly(file) {
            return RenamePlan(blockingError: "\(name) is declared in generated code and cannot be renamed.")
        }
        var plan = RenamePlan(warnings: await fieldNameWarnings(name, of: stub, newName: newName))
        var accessor = ComponentAccessor()
        if stub.kind == .recordKind {
            accessor = await componentAccessor(name, of: stub, context: context, environment: environment)
            if let problem = accessor.problem {
                return RenamePlan(blockingError: problem)
            }
        }
        let targets = [id] + accessor.targets
        let declaringFiles = [file.standardizedFileURL] + accessor.files
        let found = await collectEntries(
            targets, oldName: name, newName: newName, declaringFiles: declaringFiles,
            staticImportOwners: [declaringClass], anonymous: [], context: context, environment: environment
        )
        plan.entries = found.entries
        if await Self.fieldDescription(declaringClass: declaringClass, name: name, index: index) == "enum constant" {
            plan.entries = await addSwitchLabelEntries(
                plan.entries, owner: stub, oldName: name, newName: newName, context: context, environment: environment
            )
        }
        if stub.kind == .recordKind {
            plan.entries = await addCompactConstructorEntries(
                plan.entries, record: stub, oldName: name, newName: newName, environment: environment
            )
        }
        let field = stub.fields.first { $0.name == name }
        await guardFieldMeaning(
            &plan, field: JavaFieldRenameCapture.Field(
                owner: stub, name: name, isStatic: field?.modifiers.contains(.staticFlag) ?? false,
                isPrivate: field?.modifiers.contains(.privateFlag) ?? false
            ),
            newName: newName, environment: environment
        )
        if plan.blockingError == nil, !accessor.members.isEmpty {
            plan.blockingError = await methodConflict(
                accessor.members, oldName: name, newName: newName, usages: found.usages, environment: environment
            )
        }
        finish(&plan)
        return plan
    }

    /// The clashes a field rename only warns about: they don't compile, or keep their old names.
    private func fieldNameWarnings(_ name: String, of stub: JavaClassStub, newName: String) async -> [String] {
        var warnings: [String] = []
        let hierarchy = await JavaMemberLookup.supertypeClosure(of: stub.qualifiedName, index: index)
        for cls in [stub.qualifiedName] + hierarchy.sorted().filter({ $0 != stub.qualifiedName }) {
            let candidate = await index.classStub(qualifiedName: cls)
            if candidate?.fields.contains(where: { $0.name == newName }) == true {
                warnings.append("\(cls) already has a field named \(newName).")
                break
            }
        }
        // Getters and setters keep their names; tell the user they exist.
        let capitalized = name.prefix(1).uppercased() + name.dropFirst()
        let accessors = ["get", "set", "is"].map { $0 + capitalized }
        let present = Set(stub.methods.filter { accessors.contains($0.name) }.map(\.name))
        if !present.isEmpty {
            warnings.append("\(present.sorted().joined(separator: ", ")) is not renamed with the field.")
        }
        return warnings
    }

    /// A record component also names its accessor: `x()` follows the component.
    private struct ComponentAccessor {
        var targets: [JavaSymbolID] = []
        var files: [URL] = []
        var members: [JavaMethodFamilyMember] = []
        var problem: String?
    }

    /// An explicit accessor joins the search through its family; the implicit one is searched by ID.
    private func componentAccessor(
        _ name: String, of record: JavaClassStub, context: NavigationContext, environment: JavaReferenceEnvironment
    ) async -> ComponentAccessor {
        let accessor = JavaSymbolID.method(declaringClass: record.qualifiedName, name: name, parameterKeys: [])
        let index = self.index
        let members = await scoped(environment, context) { await JavaMethodFamily.members(of: accessor, index: index) }
        var result = ComponentAccessor()
        for member in members {
            guard case .source(let file, _)? = member.origin else {
                result.problem = "\(name)() implements a library method: cannot rename the record component."
                return result
            }
            result.files.append(file.standardizedFileURL)
            result.targets.append(.method(
                declaringClass: member.declaringClass, name: name, parameterKeys: JavaTypeKeys.keys(of: member.method)
            ))
        }
        if members.isEmpty {
            result.targets.append(accessor)
        }
        result.members = members.isEmpty ? [Self.implicitAccessor(name, of: record)] : members
        return result
    }

    /// The accessor a record declares for a component without writing it.
    private static func implicitAccessor(_ name: String, of record: JavaClassStub) -> JavaMethodFamilyMember {
        let method = JavaMethodStub(name: name, parameters: [], returnType: .void, modifiers: .publicFlag)
        return JavaMethodFamilyMember(declaringClass: record.qualifiedName, method: method, origin: record.origin)
    }

    static func fieldDescription(declaringClass: String, name: String, index: JavaIndex) async -> String {
        guard let stub = await index.classStub(qualifiedName: declaringClass) else { return "field" }
        if stub.kind == .recordKind { return "record component" }
        if stub.kind == .enumKind, let field = stub.fields.first(where: { $0.name == name }),
           case .classType(let type, _, _) = field.type, type == declaringClass {
            return "enum constant"
        }
        return "field"
    }

    // MARK: - Shared

    private func scoped<T: Sendable>(
        _ environment: JavaReferenceEnvironment, _ context: NavigationContext, _ body: @escaping () async -> T
    ) async -> T {
        guard let url = context.document.url else { return await body() }
        let scope = environment.queryScope(for: url)
        let reader = environment.openBuffer
        return await JavaIndex.$queryScope.withValue(scope) {
            await JavaMemberLookup.$sourceTextProvider.withValue(reader) {
                await body()
            }
        }
    }

    private func finish(_ plan: inout RenamePlan) {
        if plan.entries.contains(where: \.isReadOnly) {
            plan.warnings.append("Some usages are in generated files and will not be changed.")
        }
        let ambiguous = plan.entries.filter(\.isAmbiguous).count
        if ambiguous > 0 {
            plan.warnings.append(
                "\(ambiguous) usage\(ambiguous == 1 ? "" : "s") could not be resolved exactly and will not be changed unless selected."
            )
        }
    }

    private static func sorted(_ entries: [RenamePlanEntry]) -> [RenamePlanEntry] {
        entries.sorted {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
    }

    /// Usages of every target (declarations included) plus static imports, deduped and sorted.
    private func collectEntries(
        _ targets: [JavaSymbolID], oldName: String, newName: String, declaringFiles: [URL], staticImportOwners: [String],
        anonymous: [JavaUsage], context: NavigationContext, environment: JavaReferenceEnvironment
    ) async -> (entries: [RenamePlanEntry], usages: [JavaUsage]) {
        let documentURL = context.document.url?.standardizedFileURL
        let extra = declaringFiles + [documentURL].compactMap { $0 }
        let searchRoots = roots.isEmpty ? extra : roots
        var usages = anonymous
        var seenFiles = Set<String>()
        for target in targets {
            let found = await JavaUsageSearch.collect(
                target, candidates: candidates, roots: searchRoots, environment: environment, includeDeclarations: true
            )
            usages += found
            for usage in found { seenFiles.insert(usage.url.standardizedFileURL.path) }
        }
        // Declaring files and the open document count even when outside the searched roots.
        for file in extra where seenFiles.insert(file.path).inserted {
            guard let text = await environment.text(of: file) else { continue }
            for target in targets {
                usages += await JavaFileUsageResolver.usages(of: target, source: text, url: file, environment: environment)
            }
        }

        var seen = Set<String>()
        var entries: [RenamePlanEntry] = []
        func add(_ usage: JavaUsage) {
            let key = "\(usage.url.standardizedFileURL.path):\(usage.byteRange.lowerBound)"
            guard seen.insert(key).inserted else { return }
            entries.append(entry(for: usage, url: usage.url, newName: newName, readOnly: isReadOnly(usage.url)))
        }
        for usage in usages { add(usage) }

        if !staticImportOwners.isEmpty {
            var files = Set(await candidates.candidateFiles(containing: oldName, in: searchRoots).map(\.standardizedFileURL))
            for file in extra { files.insert(file) }
            for file in files.sorted(by: { $0.path < $1.path }) {
                guard let text = await environment.text(of: file), text.contains("import static") else { continue }
                for owner in Set(staticImportOwners) {
                    for usage in Self.staticImportUsages(owner: owner, member: oldName, in: text, url: file) { add(usage) }
                }
            }
        }
        return (Self.sorted(entries), usages)
    }

    /// The member name inside `import static pkg.Owner.member;` (wildcard imports need no edit).
    static func staticImportUsages(owner: String, member: String, in text: String, url: URL) -> [JavaUsage] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?m)^[ \t]*import[ \t]+static[ \t]+([A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*)"#
        ) else { return [] }
        let ns = text as NSString
        let locator = JavaUsageLocator(url: url, text: text)
        let length = (member as NSString).length
        var result: [JavaUsage] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let nameRange = match.range(at: 1)
            guard ns.substring(with: nameRange) == "\(owner).\(member)" else { continue }
            let start = nameRange.location + nameRange.length - length
            result.append(locator.usage(
                byteRange: byteRange(NSRange(location: start, length: length), in: text), kind: .import, confidence: .exact
            ))
        }
        return result
    }

    /// `case RED:` labels name an enum constant without a qualifier, and the usage resolver does not
    /// type the switch selector. The label is exact when no other project enum has a constant of
    /// that name; otherwise it is flagged ambiguous so the preview asks the user.
    private func addSwitchLabelEntries(
        _ entries: [RenamePlanEntry], owner: JavaClassStub, oldName: String, newName: String,
        context: NavigationContext, environment: JavaReferenceEnvironment
    ) async -> [RenamePlanEntry] {
        let others = await index.projectClassStubs().filter {
            $0.kind == .enumKind && $0.qualifiedName != owner.qualifiedName && $0.fields.contains { $0.name == oldName }
        }
        let confidence: JavaUsage.Confidence = others.isEmpty ? .exact : .ambiguous
        var files = Set(await candidates.candidateFiles(containing: oldName, in: roots).map(\.standardizedFileURL))
        if case .source(let file, _) = owner.origin { files.insert(file.standardizedFileURL) }
        if let url = context.document.url { files.insert(url.standardizedFileURL) }
        var result = entries
        var seen = Set(entries.map { "\($0.url.standardizedFileURL.path):\($0.range.start.utf16Offset)" })
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let text = await environment.text(of: file), text.contains("case"),
                  let tree = JavaSyntaxParser().parse(text) else { continue }
            let locator = JavaUsageLocator(url: file, text: text)
            var stack = [tree.rootNode]
            while let node = stack.popLast() {
                if node.type == "switch_label" {
                    for child in node.namedChildren where child.type == "identifier" && child.text == oldName {
                        let usage = locator.usage(byteRange: child.byteRange, kind: .read, confidence: confidence)
                        if seen.insert("\(file.path):\(usage.utf16Range.location)").inserted {
                            result.append(entry(for: usage, url: file, newName: newName, readOnly: isReadOnly(file)))
                        }
                    }
                }
                stack.append(contentsOf: node.namedChildren.reversed())
            }
        }
        return Self.sorted(result)
    }

    /// In a compact canonical constructor the component names are implicit parameters; their uses
    /// in the body are the component and follow it.
    private func addCompactConstructorEntries(
        _ entries: [RenamePlanEntry], record: JavaClassStub, oldName: String, newName: String,
        environment: JavaReferenceEnvironment
    ) async -> [RenamePlanEntry] {
        guard case .source(let file, _) = record.origin,
              let text = await environment.text(of: file),
              let tree = JavaSyntaxParser().parse(text) else { return entries }
        var found: [JavaUsage] = []
        let locator = JavaUsageLocator(url: file, text: text)
        var stack = [(node: tree.rootNode, inCompact: false)]
        while let (node, inCompact) = stack.popLast() {
            var inside = inCompact
            if node.type == "compact_constructor_declaration" {
                inside = node.child(byFieldName: "name")?.text == record.simpleName
            }
            if inside, node.type == "identifier", node.text == oldName, let parent = node.parent,
               parent.type != "compact_constructor_declaration",
               !(parent.type == "field_access" && parent.child(byFieldName: "field")?.byteRange == node.byteRange),
               !(parent.type == "method_invocation" && parent.child(byFieldName: "name")?.byteRange == node.byteRange) {
                found.append(locator.usage(byteRange: node.byteRange, kind: .read, confidence: .exact))
            }
            stack.append(contentsOf: node.namedChildren.reversed().map { (node: $0, inCompact: inside) })
        }
        var result = entries
        var seen = Set(entries.map { "\($0.url.standardizedFileURL.path):\($0.range.start.utf16Offset)" })
        for usage in found where seen.insert("\(file.standardizedFileURL.path):\(usage.utf16Range.location)").inserted {
            result.append(entry(for: usage, url: file, newName: newName, readOnly: isReadOnly(file)))
        }
        return Self.sorted(result)
    }
}
