import EditorIntelligence
import Foundation

/// Which labels ``SwiftCodeVisionProvider`` produces.
public struct SwiftCodeVisionOptions: Sendable, Equatable {
    public var usages: Bool
    /// `implementations` above protocols and their requirements, `subclasses` above classes that
    /// have some, `overrides` above class members that are overridden.
    public var implementations: Bool

    public init(usages: Bool = true, implementations: Bool = true) {
        self.usages = usages
        self.implementations = implementations
    }

    public var isAnyEnabled: Bool { usages || implementations }
}

/// Code vision for Swift: usage and implementation counts above types and functions, from the
/// project's own index, so they need no build.
///
/// Resolution is syntactic. A use of the same name that cannot be tied to any declaration (a member
/// of a value whose type the text does not state, say) might be a use of the declaration, so its
/// count reads `3+ usages`, and no label at all when nothing was counted. It never claims
/// "no usages" it cannot prove.
public actor SwiftCodeVisionProvider: CodeVisionProviding {
    static let maxAnchors = 400
    /// Most declarations searched for in one request.
    static let maxSearches = 40
    /// Most files one request reads.
    static let maxFiles = 600
    private static let maxCachedEntries = 3000

    private let index: SwiftIndex
    private let optionsSource: @Sendable () -> SwiftCodeVisionOptions
    private var cache: [String: [CodeVisionEntry]] = [:]

    public init(index: SwiftIndex, options: @escaping @Sendable () -> SwiftCodeVisionOptions = { .init() }) {
        self.index = index
        self.optionsSource = options
    }

    struct Declared: Sendable {
        var declaration: SwiftFileModel.Declaration
        /// The type it is a member of; nil at the top level.
        var owner: String?
        var ownerKind: SwiftFileModel.Kind?
    }

    /// The types and functions of a file, in order. Extensions, initializers and properties get no
    /// lens of their own.
    static func declarations(in model: SwiftFileModel) -> [Declared] {
        var result: [Declared] = []
        func visit(_ declarations: [SwiftFileModel.Declaration], owner: String?, kind: SwiftFileModel.Kind?) {
            for declaration in declarations where result.count < maxAnchors {
                if !declaration.nameBytes.isEmpty, declaration.kind.isNominalType || declaration.kind == .function {
                    result.append(Declared(declaration: declaration, owner: owner, ownerKind: kind))
                }
                if declaration.kind.isNominalType || declaration.kind == .extension {
                    visit(declaration.members, owner: declaration.name, kind: declaration.kind)
                }
            }
        }
        visit(model.declarations, owner: nil, kind: nil)
        return result
    }

    public func codeVisionAnchors(for document: Document) async -> [Int] {
        guard document.languageIdentifier == SwiftAnalysis.languageIdentifier, optionsSource().isAnyEnabled,
              let parsed = await SwiftAnalysis.parse(document: document) else { return [] }
        return Self.declarations(in: parsed.model).map {
            parsed.text.utf16Range(bytes: $0.declaration.nameBytes).lowerBound
        }
    }

    public func codeVision(for document: Document, anchors: [Int]) async -> [CodeVisionLens] {
        let options = optionsSource()
        guard document.languageIdentifier == SwiftAnalysis.languageIdentifier, options.isAnyEnabled,
              let parsed = await SwiftAnalysis.parse(document: document) else { return [] }
        if await index.isBuilding { return anchors.map { CodeVisionLens(utf16Offset: $0) } }
        let url = document.url
        if let url { await index.noteOpenDocument(url: url, text: parsed.text.source) }
        let generation = await index.generation
        let wanted = Set(anchors)
        var lenses: [CodeVisionLens] = []
        var pending: [(offset: Int, key: String, declared: Declared)] = []
        for declared in Self.declarations(in: parsed.model) {
            let offset = parsed.text.utf16Range(bytes: declared.declaration.nameBytes).lowerBound
            guard wanted.contains(offset) else { continue }
            let key = "\(url?.path ?? "")|\(declared.declaration.nameBytes.lowerBound)|\(declared.declaration.name)|\(generation)|\(options.usages)|\(options.implementations)"
            if let cached = cache[key] {
                lenses.append(CodeVisionLens(utf16Offset: offset, entries: cached))
            } else if pending.count < Self.maxSearches {
                pending.append((offset, key, declared))
            }
        }
        let usages = options.usages ? await usageCounts(pending.map(\.declared), current: parsed, url: url) : [:]
        for item in pending {
            guard !Task.isCancelled else { return [] }
            var entries: [CodeVisionEntry] = []
            if let count = usages[item.declared.declaration.nameBytes.lowerBound],
               let label = Self.usageLabel(count: count.found, isPartial: count.isPartial) {
                entries.append(CodeVisionEntry(id: "usages", text: label))
            }
            if options.implementations, let entry = await implementations(of: item.declared, file: url) {
                entries.append(entry)
            }
            if cache.count >= Self.maxCachedEntries { cache.removeAll() }
            cache[item.key] = entries
            lenses.append(CodeVisionLens(utf16Offset: item.offset, entries: entries))
        }
        return Task.isCancelled ? [] : lenses
    }

    // MARK: Usages

    struct Count: Equatable {
        var found = 0
        /// A same-named use resolved to nothing, or not every file was read.
        var isPartial = false
    }

    static func usageLabel(count: Int, isPartial: Bool) -> String? {
        if isPartial { return count == 0 ? nil : "\(count)+ usages" }
        return count == 0 ? "no usages" : count == 1 ? "1 usage" : "\(count) usages"
    }

    /// Counts for all of `declared` in one pass: each file is parsed once and each use of one of
    /// their names resolved once. Keyed by the declaration's name offset.
    private func usageCounts(_ declared: [Declared], current: SwiftParsed, url: URL?) async -> [Int: Count] {
        guard !declared.isEmpty else { return [:] }
        var counts: [Int: Count] = [:]
        var byIdentity: [String: Int] = [:]
        var byName: [String: [Int]] = [:]
        var shared = Set<String>()
        for item in declared {
            let declaration = item.declaration
            let offset = declaration.nameBytes.lowerBound
            counts[offset] = Count()
            byIdentity[SwiftResolver.Target.declarationIdentity(
                url: url, nameBytes: declaration.nameBytes, name: declaration.name)] = offset
            byName[declaration.name, default: []].append(offset)
            // A local or private declaration cannot be named from another file.
            if declaration.access > .fileprivate { shared.insert(declaration.name) }
        }

        func merge(_ tally: Tally) {
            for identity in tally.identities {
                if let offset = byIdentity[identity] { counts[offset]?.found += 1 }
            }
            for name in tally.unresolved {
                for offset in byName[name] ?? [] { counts[offset]?.isPartial = true }
            }
        }

        merge(await tally(current, url: url, names: Set(byName.keys)))
        var files: [URL: Set<String>] = [:]
        for name in shared {
            for file in await index.candidateFiles(mentioning: name) where file != url?.standardizedFileURL {
                files[file, default: []].insert(name)
            }
        }
        let ordered = files.keys.sorted { $0.path < $1.path }
        for file in ordered.prefix(Self.maxFiles) {
            if Task.isCancelled { break }
            guard let source = await index.source(for: file), let parsed = SwiftAnalysis.parse(source) else { continue }
            merge(await tally(parsed, url: file, names: files[file] ?? []))
        }
        for file in ordered.dropFirst(Self.maxFiles) {
            for name in files[file] ?? [] {
                for offset in byName[name] ?? [] { counts[offset]?.isPartial = true }
            }
        }
        return counts
    }

    /// What one file's uses of `names` resolve to.
    private struct Tally {
        var identities: [String] = []
        var unresolved = Set<String>()
    }

    private func tally(_ parsed: SwiftParsed, url: URL?, names: Set<String>) async -> Tally {
        var tally = Tally()
        let resolver = SwiftResolver(index: index, model: parsed.model, url: url)
        for use in parsed.model.uses where names.contains(use.name) {
            if Task.isCancelled { break }
            var expected: String?
            if case .implicitMember = use.role {
                expected = await SwiftExpectedType.find(at: use.bytes.lowerBound, parsed: parsed, resolver: resolver)
            }
            if let target = await resolver.target(forNameAt: use.bytes, expected: expected) {
                if let identity = target.identity { tally.identities.append(identity) }
            } else {
                tally.unresolved.insert(use.name)
            }
        }
        return tally
    }

    // MARK: Implementations

    /// Counted the way Go to Implementation finds them, which is where a click leads.
    private func implementations(of declared: Declared, file: URL?) async -> CodeVisionEntry? {
        let declaration = declared.declaration
        if declaration.kind.isNominalType {
            guard declaration.kind == .protocol || declaration.kind == .class else { return nil }
            let count = Set(await index.subtypes(of: declaration.name, visibleFrom: file).map(\.declaration.name)).count
            if declaration.kind == .protocol {
                return Self.entry("implementations", count, "implementation", "implementations")
            }
            return count == 0 ? nil : Self.entry("subclasses", count, "subclass", "subclasses")
        }
        guard let owner = declared.owner, !declaration.isStatic, declaration.access > .private else { return nil }
        let ownerTypes = await index.types(named: owner, visibleFrom: file)
        let ownerKind = ownerTypes.first { $0.declaration.kind.isNominalType }?.declaration.kind ?? declared.ownerKind
        guard ownerKind == .protocol || ownerKind == .class else { return nil }
        let labels = declaration.parameters.map(\.label)
        var queue = [owner]
        var seen: Set<String> = [owner]
        var count = 0
        while !queue.isEmpty, seen.count < 200 {
            for ref in await index.subtypes(of: queue.removeFirst(), visibleFrom: file) {
                let name = ref.declaration.name
                guard seen.insert(name).inserted else { continue }
                queue.append(name)
                count += await index.members(ofType: name, visibleFrom: file).filter {
                    $0.owner == name && $0.declaration.name == declaration.name
                        && $0.declaration.parameters.map(\.label) == labels
                }.count
            }
        }
        if ownerKind == .protocol { return Self.entry("implementations", count, "implementation", "implementations") }
        return count == 0 ? nil : Self.entry("overrides", count, "override", "overrides")
    }

    private static func entry(_ id: String, _ count: Int, _ singular: String, _ plural: String) -> CodeVisionEntry {
        CodeVisionEntry(id: id, text: count == 0 ? "no \(plural)" : "\(count) \(count == 1 ? singular : plural)")
    }
}
