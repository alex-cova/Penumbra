import EditorIntelligence
import Foundation

/// Project Swift files, indexed off the keystroke path. A query reads an open buffer's text when
/// the host has one and the indexed tree otherwise, so what a user typed but did not save is seen.
///
/// Names are looked up by simple name and filtered by module: a file sees its own module and the
/// modules it imports. Without a module map (no SwiftPM model) every file is one module. The
/// standard library and the SDK are not indexed, so a type from them has no members here.
public actor SwiftIndex {
    public init() {}
    public struct TypeRef: Sendable {
        public var url: URL
        public var declaration: SwiftFileModel.Declaration
        public var module: String?
    }

    public struct MemberRef: Sendable {
        public var url: URL
        public var declaration: SwiftFileModel.Declaration
        /// The type the member was found through, which is the declaring type or the extended one.
        public var owner: String
        public var isInExtension: Bool
    }

    public struct ExportRef: Sendable {
        public var name: String
        public var url: URL
        public var kind: SwiftFileModel.Kind
        public var signature: String
        public var module: String?
    }

    public struct PaletteSymbol: Sendable, Equatable {
        public var name: String
        public var container: String
        public var url: URL
        public var kind: SwiftFileModel.Kind
        public var nameBytes: Range<Int>
    }

    public struct ExternalUse: Sendable {
        public var url: URL
        public var source: String
        public var ranges: [Range<Int>]
    }

    /// Source files the last walk left out because they are over the size limit (1 MiB). Without
    /// this the skip is silent: the file opens, but nothing in it is indexed (F25).
    public var oversizedFiles: [URL] { storage.oversizedFiles }

    private var storage = SourceFileIndex<SwiftFileModel>(configuration: .swiftFiles)
    private var moduleByFile: [URL: String] = [:]
    private var moduleResolver: (@Sendable (URL) -> String?)?
    private var bufferHashes: [URL: Int] = [:]

    private var typesByName: [String: [TypeRef]] = [:]
    private var extensionsByName: [String: [TypeRef]] = [:]
    private var topLevelByName: [String: [TypeRef]] = [:]
    private var subtypesByName: [String: [TypeRef]] = [:]
    private var names: [String: Set<URL>] = [:]
    /// A file's palette symbols with each name's signature, so a lookup skips a name that cannot match
    /// without running the matcher on it (F27).
    private struct FileSymbols {
        var symbols: [PaletteSymbol]
        var signatures: [NameSignature]
    }
    private var symbolsByFile: [URL: FileSymbols] = [:]
    /// The names of ``typesByName`` and ``topLevelByName`` with their signatures, flat for a fast scan.
    /// Built on the first lookup after a change and dropped by the next one.
    private var exportScan: (types: [(name: String, signature: NameSignature)], topLevel: [(name: String, signature: NameSignature)])?
    /// Module surfaces by module name: built on demand from the indexed models, and dropped on
    /// every mutation (a file's declarations, imports or operators may have changed).
    private var surfaceCache: [String: SwiftModuleSurface] = [:]
    /// Typealias names by what they name; built on demand, dropped with the other caches.
    private var aliasesByTarget: [String: [String]]?

    // MARK: Configuration

    public func setOpenBufferLookup(_ lookup: (@Sendable (URL) async -> String?)?) {
        storage.setOpenBufferLookup(lookup)
    }

    /// Tells the index which module a file belongs to (SwiftPM target directories). Applies to
    /// every file at once and to the ones indexed afterwards.
    public func setModuleResolver(_ resolver: (@Sendable (URL) -> String?)?) {
        moduleResolver = resolver
        let snapshot = storage.storedFiles
        clearTables()
        for (url, model) in snapshot { add(url, model) }
    }

    public func module(of url: URL) -> String? {
        moduleByFile[url.standardizedFileURL]
    }

    /// What `module` shows the rest of the project, or `nil` when the index does not know it (the
    /// SDK, dependencies, anything outside the module resolver). Built from the indexed models and
    /// cached until the next mutation.
    public func moduleSurface(_ module: String) -> SwiftModuleSurface? {
        if let cached = surfaceCache[module] { return cached }
        var files: [SwiftFileModel] = []
        for (url, name) in moduleByFile where name == module {
            guard let model = storage.file(at: url) else { continue }
            files.append(model)
        }
        guard !files.isEmpty else { return nil }
        let surface = SwiftModuleSurface.build(files: files)
        surfaceCache[module] = surface
        return surface
    }

    // MARK: Building

    /// Rebuilds the index for `root` (or clears it). A newer call wins; a cancelled one does not publish.
    public func setRoot(_ root: URL?) async {
        if Task.isCancelled { return }
        let walk = storage.beginWalk(root: root)
        guard let standardized = walk.root else {
            storage.setOversizedFiles([])
            replaceAll([:])
            storage.finishWalk(walk.token)
            return
        }
        let configuration = storage.configuration
        let (urls, oversized) = await Task.detached {
            SourceFileIndex<SwiftFileModel>.enumerateReportingOversized(root: standardized, configuration: configuration)
        }.value
        guard storage.isCurrent(walk.token), !Task.isCancelled else {
            storage.cancelWalk(walk.token)
            return
        }
        let parsed = await SourceFileIndex<SwiftFileModel>.parseAll(urls, configuration: configuration)
        guard storage.isCurrent(walk.token), !Task.isCancelled else {
            storage.cancelWalk(walk.token)
            return
        }
        let merged = storage.mergingPending(into: parsed)
        storage.setOversizedFiles(oversized)
        replaceAll(merged)
        storage.finishWalk(walk.token)
    }

    public func applyFileChanges(_ urls: [URL]) {
        for url in urls {
            let standardized = url.standardizedFileURL
            guard SwiftPaths.isSourceFile(standardized), !SwiftPaths.isSkipped(standardized) else { continue }
            let model: SwiftFileModel?
            if FileManager.default.fileExists(atPath: standardized.path),
               let source = SourceFileIndex<SwiftFileModel>.readDisk(standardized, maxBytes: storage.configuration.maxBytes) {
                model = storage.parse(source, url: standardized)
            } else {
                model = nil
            }
            storage.recordPending(standardized, model)
            bufferHashes[standardized] = nil
            replace(standardized, with: model)
        }
    }

    /// The editor has `text` open for `url`. A changed buffer replaces the file's entry, so a member
    /// typed a moment ago is found without a save.
    public func noteOpenDocument(url: URL, text: String) {
        let standardized = url.standardizedFileURL
        guard SwiftPaths.isSourceFile(standardized), !SwiftPaths.isSkipped(standardized) else { return }
        let key = text.hashValue
        if bufferHashes[standardized] == key, storage.file(at: standardized) != nil { return }
        guard let parsed = SwiftAnalysis.parse(text) else { return }
        bufferHashes[standardized] = key
        replace(standardized, with: parsed.model)
    }

    public func contains(_ url: URL) -> Bool {
        storage.contains(url)
    }

    public var fileCount: Int { storage.fileCount }
    /// Moves on with every change to the indexed files, for results worth caching.
    public private(set) var generation = 0
    /// How much of ``generation`` each file's own changes account for.
    private var changesByFile: [URL: Int] = [:]
    private var surfaceGeneration = 0

    /// What a result about `file` that was read from the *other* files depends on.
    struct ExternalStamp: Sendable, Equatable {
        /// Moves on when any file declares something else, `file` included; not when code only
        /// changes inside a body or moves to another offset.
        var surface: Int
        /// Moves on with every change to a file other than `file`.
        var otherFiles: Int
    }

    func externalStamp(for file: URL) -> ExternalStamp {
        ExternalStamp(surface: surfaceGeneration, otherFiles: generation - changesByFile[file.standardizedFileURL, default: 0])
    }

    /// A walk of the project is running, so the index is empty or still holds the previous project.
    public var isBuilding: Bool { storage.isBuilding }

    public func model(for url: URL) async -> SwiftFileModel? {
        let standardized = url.standardizedFileURL
        await refresh(standardized)
        return storage.file(at: standardized)
    }

    /// The text the editor shows for `url`, else the file on disk when it is indexed.
    /// The open buffer is tried at the standardized URL, then at `url` itself.
    public func source(for url: URL) async -> String? {
        let standardized = url.standardizedFileURL
        if let openBuffer = storage.openBuffer {
            if let text = await openBuffer(standardized) { return text }
            if standardized != url, let text = await openBuffer(url) { return text }
        }
        guard storage.contains(standardized) else { return nil }
        return SourceFileIndex<SwiftFileModel>.readDisk(standardized, maxBytes: storage.configuration.maxBytes)
    }

    private func refresh(_ url: URL) async {
        guard let openBuffer = storage.openBuffer, SwiftPaths.isSourceFile(url) else { return }
        guard let text = await openBuffer(url) else { return }
        noteOpenDocument(url: url, text: text)
    }

    // MARK: Lookups

    /// Files that declare or extend `name`, so they can be refreshed from open buffers first.
    private func declaringFiles(of name: String) -> Set<URL> {
        var result = Set<URL>()
        for ref in typesByName[name] ?? [] { result.insert(ref.url) }
        for ref in extensionsByName[name] ?? [] { result.insert(ref.url) }
        return result
    }

    /// Nominal types and typealiases named `name` that `file` can see.
    public func types(named name: String, visibleFrom file: URL?) async -> [TypeRef] {
        for url in declaringFiles(of: name) { await refresh(url) }
        return visible(typesByName[name] ?? [], from: file)
    }

    public func topLevel(named name: String, visibleFrom file: URL?) async -> [TypeRef] {
        for ref in topLevelByName[name] ?? [] { await refresh(ref.url) }
        return visible(topLevelByName[name] ?? [], from: file)
    }

    /// Types and extensions that list `name` as a superclass or protocol.
    public func subtypes(of name: String, visibleFrom file: URL?) async -> [TypeRef] {
        visible(subtypesByName[name] ?? [], from: file)
    }

    /// Every type and extension below `name`: its subtypes, theirs in turn, up to `limit`.
    public func descendants(of name: String, visibleFrom file: URL?, limit: Int = 200) -> [TypeRef] {
        var result: [TypeRef] = []
        var queue = [name]
        var seen: Set<String> = [name]
        while !queue.isEmpty, result.count < limit {
            let current = queue.removeFirst()
            for ref in visible(subtypesByName[current] ?? [], from: file) {
                result.append(ref)
                if seen.insert(ref.declaration.name).inserted { queue.append(ref.declaration.name) }
            }
        }
        return result
    }

    /// Direct supertypes of `name`: what its declaration and its extensions list.
    public func supertypes(of name: String, visibleFrom file: URL?) async -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for ref in visible((typesByName[name] ?? []) + (extensionsByName[name] ?? []), from: file) {
            for inherited in ref.declaration.inherits where seen.insert(inherited).inserted {
                result.append(inherited)
            }
        }
        return result
    }

    /// The members of `name` and of everything it inherits or conforms to, with extensions merged.
    /// A member the type declares shadows an inherited one of the same name and labels. A
    /// `private` member is listed only to the file that declares it.
    public func members(ofType name: String, visibleFrom file: URL?) async -> [MemberRef] {
        var reached: [String] = []
        var queue = [name]
        var seen = Set<String>()
        while !queue.isEmpty, seen.count < 64 {
            let current = queue.removeFirst()
            guard seen.insert(current).inserted else { continue }
            reached.append(current)
            for url in declaringFiles(of: current) { await refresh(url) }
            for ref in visible((typesByName[current] ?? []) + (extensionsByName[current] ?? []), from: file) {
                if ref.declaration.kind == .typeAlias, let target = ref.declaration.typeName { queue.append(target) }
                queue.append(contentsOf: ref.declaration.inherits)
            }
        }
        var result: [MemberRef] = []
        var keys = Set<String>()
        let current = file?.standardizedFileURL
        for typeName in reached {
            let refs = visible(typesByName[typeName] ?? [], from: file) + visible(extensionsByName[typeName] ?? [], from: file)
            for ref in refs {
                for member in ref.declaration.members {
                    if member.access <= .fileprivate, ref.url != current { continue }
                    if member.kind.isNominalType || member.kind == .extension { continue }
                    let key = "\(member.kind.rawValue):\(member.name):\(member.parameters.map { $0.label ?? "_" }.joined(separator: ","))"
                    guard keys.insert(key).inserted else { continue }
                    result.append(MemberRef(
                        url: ref.url, declaration: member, owner: typeName,
                        isInExtension: ref.declaration.kind == .extension
                    ))
                }
            }
        }
        return result
    }

    /// The members `name` and its extensions declare themselves, with nothing inherited.
    public func declaredMembers(ofType name: String, visibleFrom file: URL?) async -> [MemberRef] {
        for url in declaringFiles(of: name) { await refresh(url) }
        var result: [MemberRef] = []
        for ref in visible(typesByName[name] ?? [], from: file) {
            for member in ref.declaration.members where !member.kind.isNominalType && member.kind != .extension {
                result.append(MemberRef(url: ref.url, declaration: member, owner: name, isInExtension: false))
            }
        }
        for ref in visible(extensionsByName[name] ?? [], from: file) {
            for member in ref.declaration.members where !member.kind.isNominalType && member.kind != .extension {
                result.append(MemberRef(url: ref.url, declaration: member, owner: name, isInExtension: true))
            }
        }
        return result
    }

    /// Types nested in `name`.
    public func nestedTypes(in name: String, visibleFrom file: URL?) async -> [TypeRef] {
        var result: [TypeRef] = []
        for ref in visible((typesByName[name] ?? []) + (extensionsByName[name] ?? []), from: file) {
            for member in ref.declaration.members where member.kind.isNominalType || member.kind == .typeAlias {
                result.append(TypeRef(url: ref.url, declaration: member, module: ref.module))
            }
        }
        return result
    }

    /// Everything written about the type called `name`, private members included: its declarations,
    /// its extensions, and the typealiases that name it (an extension of one adds to the type).
    public func surface(ofType name: String) async -> (types: [TypeRef], extensions: [TypeRef], aliases: [String]) {
        for url in declaringFiles(of: name) { await refresh(url) }
        let aliases = aliasesByTarget ?? typesByName.values.joined().reduce(into: [:]) { result, ref in
            guard ref.declaration.kind == .typeAlias, let target = ref.declaration.typeName else { return }
            result[target, default: []].append(ref.declaration.name)
        }
        aliasesByTarget = aliases
        return (typesByName[name] ?? [], extensionsByName[name] ?? [], aliases[name] ?? [])
    }

    /// Project declarations whose names match `prefix`, for completion across files and modules.
    public func exports(matching prefix: String, limit: Int) -> [ExportRef] {
        var matches: [ExportRef] = []
        let query = NameSignature(prefix)
        let scan = exportScan ?? makeExportScan()
        func collect(_ names: [(name: String, signature: NameSignature)], _ table: [String: [TypeRef]]) {
            for entry in names where prefix.isEmpty || entry.signature.couldMatch(query) {
                guard prefix.isEmpty || (CompletionMatcher.couldMatch(prefix, entry.name) && CompletionMatcher.matches(prefix, entry.name)),
                      let refs = table[entry.name] else { continue }
                for ref in refs where ref.declaration.access > .fileprivate {
                    matches.append(ExportRef(
                        name: entry.name, url: ref.url, kind: ref.declaration.kind,
                        signature: ref.declaration.signature, module: ref.module
                    ))
                }
                if matches.count >= limit { return }
            }
        }
        collect(scan.types, typesByName)
        if matches.count < limit { collect(scan.topLevel, topLevelByName) }
        if matches.count > limit { matches.removeSubrange(limit...) }
        return matches
    }

    private func makeExportScan() -> (types: [(name: String, signature: NameSignature)], topLevel: [(name: String, signature: NameSignature)]) {
        let scan = (
            types: typesByName.keys.map { (name: $0, signature: NameSignature($0)) },
            topLevel: topLevelByName.keys.map { (name: $0, signature: NameSignature($0)) }
        )
        exportScan = scan
        return scan
    }

    /// Files that mention `name` anywhere, a superset of the files that use the symbol.
    public func candidateFiles(mentioning name: String) -> Set<URL> {
        names[name] ?? []
    }

    /// Types and members whose names match `query`, in index order, up to `limit`.
    public func symbols(matching query: String, limit: Int) -> [PaletteSymbol] {
        guard limit > 0, !query.isEmpty else { return [] }
        let signature = NameSignature(query)
        var matches: [PaletteSymbol] = []
        for file in symbolsByFile.values {
            for index in file.symbols.indices where file.signatures[index].couldMatch(signature) {
                let symbol = file.symbols[index]
                guard CompletionMatcher.couldMatch(query, symbol.name),
                      CompletionMatcher.matches(query, symbol.name) else { continue }
                matches.append(symbol)
                if matches.count == limit { return matches }
            }
        }
        return matches
    }

    /// Every nominal type and typealias in the project, for the hierarchy and diagram code.
    public func allTypeDeclarations() -> [TypeRef] {
        typesByName.values.flatMap { $0 }
    }

    // MARK: Visibility

    private func visible(_ refs: [TypeRef], from file: URL?) -> [TypeRef] {
        guard !refs.isEmpty else { return refs }
        guard let file else { return refs }
        let standardized = file.standardizedFileURL
        let own = moduleByFile[standardized]
        let imported = Set((storage.file(at: standardized)?.imports ?? []).map(\.module))
        return refs.filter { ref in
            guard let module = ref.module, let own else { return true }
            return module == own || imported.contains(module)
        }
    }

    // MARK: Publishing

    private func clearTables() {
        generation += 1
        surfaceGeneration += 1
        changesByFile = [:]
        exportScan = nil
        aliasesByTarget = nil
        typesByName = [:]
        extensionsByName = [:]
        topLevelByName = [:]
        subtypesByName = [:]
        names = [:]
        symbolsByFile = [:]
        moduleByFile = [:]
        surfaceCache = [:]
    }

    private func replaceAll(_ models: [URL: SwiftFileModel]) {
        storage.removeAll()
        bufferHashes = [:]
        clearTables()
        for (url, model) in models { add(url, model) }
    }

    private func replace(_ url: URL, with model: SwiftFileModel?) {
        let previous = storage.file(at: url)?.surfaceFingerprint
        remove(url)
        if let model { add(url, model) }
        if model?.surfaceFingerprint != previous { surfaceGeneration += 1 }
    }

    private func noteChange(of url: URL) {
        generation += 1
        changesByFile[url, default: 0] += 1
    }

    private func add(_ url: URL, _ full: SwiftFileModel) {
        let model = full.indexed()
        noteChange(of: url)
        storage.insert(url, model)
        surfaceCache = [:]
        let module = moduleResolver?(url)
        moduleByFile[url] = module
        for declaration in model.declarations {
            register(declaration, url: url, module: module)
        }
        for name in model.identifiers {
            names[name, default: []].insert(url)
        }
        var symbols: [PaletteSymbol] = []
        collectPaletteSymbols(model.declarations, container: "", url: url, into: &symbols)
        symbolsByFile[url] = FileSymbols(symbols: symbols, signatures: symbols.map { NameSignature($0.name) })
        exportScan = nil
        aliasesByTarget = nil
    }

    private func remove(_ url: URL) {
        guard case .removed(_, let old)? = storage.remove(url) else { return }
        noteChange(of: url)
        surfaceCache = [:]
        moduleByFile[url] = nil
        symbolsByFile[url] = nil
        exportScan = nil
        aliasesByTarget = nil
        for name in old.identifiers {
            names[name]?.remove(url)
            if names[name]?.isEmpty == true { names[name] = nil }
        }
        func drop(_ table: inout [String: [TypeRef]], _ key: String) {
            table[key]?.removeAll { $0.url == url }
            if table[key]?.isEmpty == true { table[key] = nil }
        }
        func unregister(_ declaration: SwiftFileModel.Declaration) {
            switch declaration.kind {
            case .class, .struct, .enum, .actor, .protocol, .typeAlias:
                drop(&typesByName, declaration.name)
                for inherited in declaration.inherits { drop(&subtypesByName, inherited) }
            case .extension:
                drop(&extensionsByName, declaration.name)
                for inherited in declaration.inherits { drop(&subtypesByName, inherited) }
            default:
                if declaration.isTopLevel { drop(&topLevelByName, declaration.name) }
            }
            if declaration.kind.isNominalType || declaration.kind == .extension {
                declaration.members.forEach(unregister)
            }
        }
        old.declarations.forEach(unregister)
    }

    private func register(_ declaration: SwiftFileModel.Declaration, url: URL, module: String?) {
        let ref = TypeRef(url: url, declaration: declaration, module: module)
        switch declaration.kind {
        case .class, .struct, .enum, .actor, .protocol, .typeAlias:
            typesByName[declaration.name, default: []].append(ref)
            for inherited in declaration.inherits { subtypesByName[inherited, default: []].append(ref) }
        case .extension:
            extensionsByName[declaration.name, default: []].append(ref)
            for inherited in declaration.inherits { subtypesByName[inherited, default: []].append(ref) }
        default:
            if declaration.isTopLevel { topLevelByName[declaration.name, default: []].append(ref) }
        }
        if declaration.kind.isNominalType || declaration.kind == .extension {
            for member in declaration.members where member.kind.isNominalType || member.kind == .extension || member.kind == .typeAlias {
                register(member, url: url, module: module)
            }
        }
    }

    private func collectPaletteSymbols(
        _ declarations: [SwiftFileModel.Declaration], container: String, url: URL, into symbols: inout [PaletteSymbol]
    ) {
        for declaration in declarations {
            let include: Bool
            switch declaration.kind {
            case .class, .struct, .enum, .actor, .protocol, .typeAlias, .function, .property, .enumCase:
                include = !declaration.name.isEmpty
            default:
                include = false
            }
            if include {
                symbols.append(PaletteSymbol(
                    name: declaration.name, container: container, url: url,
                    kind: declaration.kind, nameBytes: declaration.nameBytes
                ))
            }
            if declaration.kind.isNominalType || declaration.kind == .extension {
                collectPaletteSymbols(declaration.members, container: declaration.name, url: url, into: &symbols)
            }
        }
    }

}

private extension SourceFileIndex.Configuration where Model == SwiftFileModel {
    static var swiftFiles: Self {
        Self(
            skipDirectories: SwiftPaths.skipDirectories,
            maxBytes: SwiftPaths.maxBytes,
            isSourceFile: { SwiftPaths.isSourceFile($0) },
            isSkipped: { SwiftPaths.isSkipped($0) },
            parse: { source, _ in SwiftAnalysis.parseModel(source) }
        )
    }
}
