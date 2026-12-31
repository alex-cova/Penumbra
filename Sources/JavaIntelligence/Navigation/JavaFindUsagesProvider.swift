import EditorIntelligence
import Foundation

/// Find Usages for Java: resolves the symbol at the caret to a ``JavaSymbolID`` and lists every
/// place the project binds to it. Runs as a primary provider for `.references`; locals are
/// answered in-file, everything else through ``JavaUsageSearch`` (one search per member of a
/// method's override family, results merged). The symbol's own declaration is not listed, but for a method the
/// methods that override or implement it are, labelled `implementation`, so one list answers both "who calls this"
/// and "who implements this" (``findUsages(source:url:utf16Offset:)``, which inspections and Code Vision count,
/// stays calls and references only).
public actor JavaFindUsagesProvider: NavigationProvider {
    public let name = "JavaFindUsages"
    private let index: JavaIndex
    private let indexPaths: JavaIndexPaths
    private let nameIndex: JavaNameIndex?
    private let roleIndex: JavaRoleIndex?
    private var roots: [URL] = []
    private var classpathModel: JavaGradleProjectModel?
    private var jdkHome: URL?
    private var referenceGraph: JavaReferenceGraph?
    private var openBuffer: (@Sendable (URL) async -> String?)?

    public init(index: JavaIndex, indexPaths: JavaIndexPaths, nameIndex: JavaNameIndex? = nil, roleIndex: JavaRoleIndex? = nil) {
        self.index = index
        self.indexPaths = indexPaths
        self.nameIndex = nameIndex
        self.roleIndex = roleIndex
    }

    /// The project's source roots (or files) searched for usages. Empty means only the file at the caret.
    public func setProjectRoots(_ roots: [URL]) {
        self.roots = roots
    }

    public func setSourceSetClasspath(_ model: JavaGradleProjectModel?, indexPaths: JavaIndexPaths) {
        classpathModel = model
    }

    public func setJDKHome(_ home: URL?) {
        jdkHome = home
    }

    /// Stored resolutions to search with; a file whose stored answer is not trusted is resolved on demand.
    public func setReferenceGraph(_ graph: JavaReferenceGraph?) {
        referenceGraph = graph
    }

    public func setOpenBufferLookup(_ lookup: (@Sendable (URL) async -> String?)?) {
        openBuffer = lookup
    }

    public nonisolated func isPrimary(for context: NavigationContext) -> Bool {
        context.kind == .references && context.document.languageIdentifier == "java"
    }

    public func provide(context: NavigationContext) async -> NavigationResult? {
        guard context.kind == .references, context.document.languageIdentifier == "java" else { return nil }
        let source = JavaNavigationText.fullText(of: context.document)
        guard !source.isEmpty else { return nil }
        let offset = context.cursor.position.utf16Offset
        let found = await declarationUsages(source: source, url: context.document.url, utf16Offset: offset)
        var implementations: [JavaDefinitionHit] = []
        if case .method? = found?.id, (found?.familyCount ?? 1) > 1, !Task.isCancelled {
            implementations = await JavaGoToImplementation.resolve(
                source: source, fileURL: context.document.url, utf16Offset: offset, index: index,
                jdkHome: jdkHome, cacheRoot: indexPaths.root, openBuffer: openBuffer
            )
        }
        var texts: [URL: String] = [:]
        for hit in implementations {
            guard let url = hit.url?.standardizedFileURL, texts[url] == nil, let text = await text(of: url) else { continue }
            texts[url] = text
        }
        return Self.result(for: found?.usages ?? [], implementations: implementations, texts: texts, document: context.document)
    }

    /// Incremental Find Usages: yields partial results as candidate files finish, then the final
    /// result with implementations. Gives up and yields nothing when the caret is not on a symbol.
    public func stream(context: NavigationContext) async -> AsyncStream<NavigationResult>? {
        guard context.kind == .references, context.document.languageIdentifier == "java" else { return nil }
        let source = JavaNavigationText.fullText(of: context.document)
        guard !source.isEmpty else { return nil }
        let offset = context.cursor.position.utf16Offset
        let environment = referenceEnvironment
        let document = context.document
        let url = context.document.url
        let roots = self.roots.isEmpty ? (url.map { [$0] } ?? []) : self.roots
        let scan = JavaTextScanCandidateSource(textProvider: openBuffer, extraFiles: url.map { [$0] } ?? [])
        let candidates = JavaIndexedOrScanningCandidates(nameIndex: nameIndex, roleIndex: roleIndex, scan: scan)
        return AsyncStream { continuation in
            let task = Task {
                guard let id = await JavaSymbolIdentity.symbolID(
                    at: offset, in: source, url: url, environment: environment
                ) else {
                    continuation.finish()
                    return
                }
                func sorted(_ usages: [JavaUsage]) -> [JavaUsage] {
                    usages.filter { $0.kind != .declaration }.sorted {
                        if $0.url.path != $1.url.path { return $0.url.path < $1.url.path }
                        return $0.byteRange.lowerBound < $1.byteRange.lowerBound
                    }
                }
                if case .local = id {
                    let usages = JavaLocalUsages.usages(of: id, in: source)
                    if let result = Self.result(for: sorted(usages), document: document) {
                        continuation.yield(result)
                    }
                    continuation.finish()
                    return
                }
                var targets = [id]
                if let file = url {
                    let scope = environment.queryScope(for: file)
                    let reader = openBuffer
                    targets = await JavaIndex.$queryScope.withValue(scope) {
                        await JavaMemberLookup.$sourceTextProvider.withValue(reader) {
                            await self.familyIDs(of: id)
                        }
                    }
                }
                var all: [JavaUsage] = []
                var seen = Set<String>()
                var yielded = 0
                for target in targets {
                    if Task.isCancelled { continuation.finish(); return }
                    for await usage in JavaUsageSearch.search(
                        target, candidates: candidates, roots: roots, environment: environment, includeDeclarations: false
                    ) {
                        if Task.isCancelled { continuation.finish(); return }
                        let key = "\(usage.url.standardizedFileURL.path):\(usage.byteRange.lowerBound)"
                        guard seen.insert(key).inserted else { continue }
                        all.append(usage)
                        if yielded == 0 || all.count - yielded >= 8 {
                            yielded = all.count
                            if let result = Self.result(for: sorted(all), document: document) {
                                continuation.yield(result)
                            }
                        }
                    }
                }
                if Task.isCancelled { continuation.finish(); return }
                let ordered = sorted(all)
                var implementations: [JavaDefinitionHit] = []
                if targets.count > 1 || targets.first.map({ if case .method = $0 { return true }; return false }) == true {
                    if url != nil {
                        implementations = await JavaGoToImplementation.resolve(
                            source: source, fileURL: url, utf16Offset: offset, index: index,
                            jdkHome: jdkHome, cacheRoot: indexPaths.root, openBuffer: openBuffer
                        )
                    }
                }
                var texts: [URL: String] = [:]
                for hit in implementations {
                    guard let file = hit.url?.standardizedFileURL, texts[file] == nil, let text = await text(of: file) else { continue }
                    texts[file] = text
                }
                if let result = Self.result(
                    for: ordered, implementations: implementations, texts: texts, document: document
                ), ordered.count != yielded || !implementations.isEmpty {
                    continuation.yield(result)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Usages (declarations excluded) of the symbol at `utf16Offset`, sorted by file then position.
    public func findUsages(source: String, url: URL?, utf16Offset: Int) async -> [JavaUsage] {
        await declarationUsages(source: source, url: url, utf16Offset: utf16Offset)?.usages ?? []
    }

    /// What project-wide inspections need about one symbol: its identity, its usages, and how many
    /// methods share its override family (1 when it overrides and is overridden by nothing).
    public struct SymbolUsages: Sendable {
        public let id: JavaSymbolID
        public let usages: [JavaUsage]
        public let familyCount: Int
    }

    private var referenceEnvironment: JavaReferenceEnvironment {
        JavaReferenceEnvironment(
            index: index, jdkHome: jdkHome, cacheRoot: indexPaths.root, openBuffer: openBuffer,
            gradleModel: classpathModel, indexPaths: classpathModel == nil ? nil : indexPaths, referenceGraph: referenceGraph
        )
    }

    public func declarationUsages(source: String, url: URL?, utf16Offset: Int) async -> SymbolUsages? {
        let environment = referenceEnvironment
        guard let id = await JavaSymbolIdentity.symbolID(at: utf16Offset, in: source, url: url, environment: environment) else {
            return nil
        }
        var all: [JavaUsage]
        var familyCount = 1
        if case .local = id {
            all = JavaLocalUsages.usages(of: id, in: source)
        } else {
            let searchRoots = roots.isEmpty ? (url.map { [$0] } ?? []) : roots
            let scan = JavaTextScanCandidateSource(textProvider: openBuffer, extraFiles: url.map { [$0] } ?? [])
            let candidates = JavaIndexedOrScanningCandidates(nameIndex: nameIndex, roleIndex: roleIndex, scan: scan)
            var targets = [id]
            if let file = url {
                let scope = environment.queryScope(for: file)
                let reader = openBuffer
                targets = await JavaIndex.$queryScope.withValue(scope) {
                    await JavaMemberLookup.$sourceTextProvider.withValue(reader) {
                        await self.familyIDs(of: id)
                    }
                }
            }
            familyCount = targets.count
            var seen = Set<String>()
            all = []
            for target in targets {
                if Task.isCancelled { return nil }
                let found = await JavaUsageSearch.collect(
                    target, candidates: candidates, roots: searchRoots, environment: environment, includeDeclarations: false
                )
                for usage in found where seen.insert("\(usage.url.standardizedFileURL.path):\(usage.byteRange.lowerBound)").inserted {
                    all.append(usage)
                }
            }
        }
        let usages = all.filter { $0.kind != .declaration }.sorted {
            if $0.url.path != $1.url.path { return $0.url.path < $1.url.path }
            return $0.byteRange.lowerBound < $1.byteRange.lowerBound
        }
        return SymbolUsages(id: id, usages: usages, familyCount: familyCount)
    }

    /// Counts usages for the requested Code Vision anchors. An unresolved declaration has no count.
    func declarationUsageCounts(source: String, url: URL?, offsets: [Int]) async -> [Int: Int] {
        guard !Task.isCancelled, let parsed = JavaParseMemo.shared.parsed(source: source, url: url) else { return [:] }
        let environment = referenceEnvironment
        let searchRoots = roots.isEmpty ? (url.map { [$0] } ?? []) : roots
        let scan = JavaTextScanCandidateSource(textProvider: environment.openBuffer, extraFiles: url.map { [$0] } ?? [])
        let candidates = JavaIndexedOrScanningCandidates(nameIndex: nameIndex, roleIndex: roleIndex, scan: scan)
        var counts: [Int: Int] = [:]
        var targetsByOffset: [Int: [JavaSymbolID]] = [:]
        var targets: Set<JavaSymbolID> = []
        for offset in offsets {
            if Task.isCancelled { return [:] }
            let resolved = await JavaSymbolIdentity.symbolIDs(
                at: offset, in: source, tree: parsed.tree, stubs: parsed.stubs, url: url, environment: environment
            )
            guard let id = resolved.first?.id else {
                continue
            }
            if case .local = id {
                counts[offset] = JavaLocalUsages.usages(of: id, in: source).filter { $0.kind != .declaration }.count
            } else {
                let family = if let url {
                    await JavaIndex.$queryScope.withValue(environment.queryScope(for: url)) {
                        await JavaMemberLookup.$sourceTextProvider.withValue(environment.openBuffer) {
                            await self.familyIDs(of: id)
                        }
                    }
                } else {
                    [id]
                }
                targetsByOffset[offset] = family
                targets.formUnion(family)
            }
        }

        let usages = await JavaUsageSearch.collect(targets: targets, candidates: candidates, roots: searchRoots, environment: environment)
        guard !Task.isCancelled else { return [:] }
        for (offset, family) in targetsByOffset {
            var locations: [URL: Set<Int>] = [:]
            for target in family {
                for usage in usages[target] ?? [] {
                    locations[usage.url.standardizedFileURL, default: []].insert(usage.byteRange.lowerBound)
                }
            }
            counts[offset] = locations.values.reduce(0) { $0 + $1.count }
        }
        return counts
    }

    /// The text of a project file as the editor sees it: an open buffer, else the file on disk.
    public func text(of file: URL) async -> String? {
        if let openBuffer, let text = await openBuffer(file) { return text }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    private func familyIDs(of id: JavaSymbolID) async -> [JavaSymbolID] {
        await JavaMethodFamily.symbolIDs(of: id, index: index)
    }

    /// The line holding `utf16Offset`, without its terminator (empty when the text is unknown).
    private static func lineText(in text: String?, at utf16Offset: Int) -> String {
        guard let text else { return "" }
        let ns = text as NSString
        let range = ns.lineRange(for: NSRange(location: min(max(0, utf16Offset), ns.length), length: 0))
        return ns.substring(with: range).trimmingCharacters(in: .newlines)
    }

    static func kindLabel(_ kind: JavaUsage.Kind) -> String {
        switch kind {
        case .declaration: return "declaration"
        case .read: return "read"
        case .write: return "write"
        case .call: return "call"
        case .typeReference: return "type"
        case .import: return "import"
        case .constructorCall: return "new"
        case .methodReference: return "method ref"
        }
    }

    static func result(
        for usages: [JavaUsage], implementations: [JavaDefinitionHit] = [], texts: [URL: String] = [:], document: Document
    ) -> NavigationResult? {
        var locations = usages.map { usage -> Location in
            let same = JavaNavigationText.sameFile(usage.url, document.url)
            let end = usage.utf16Range.location + usage.utf16Range.length
            let range = TextRange(
                start: TextPosition(line: usage.line, column: usage.column, utf16Offset: usage.utf16Range.location),
                end: TextPosition(line: usage.line, column: usage.column + usage.utf16Range.length, utf16Offset: end)
            )
            return Location(
                documentID: same ? document.id : DocumentID(),
                url: usage.url,
                range: range,
                displayName: "\(usage.url.lastPathComponent):\(usage.line + 1)",
                usage: Location.UsageInfo(
                    kindLabel: kindLabel(usage.kind), isAmbiguous: usage.confidence == .ambiguous,
                    lineText: usage.lineText, matchRange: NSRange(location: usage.column, length: usage.utf16Range.length),
                    line: usage.line
                )
            )
        }
        var seen = Set(locations.map { "\($0.url?.standardizedFileURL.path ?? ""):\($0.range.start.line):\($0.range.start.column)" })
        for hit in implementations where hit.target == .source {
            guard let url = hit.url?.standardizedFileURL,
                  seen.insert("\(url.path):\(hit.range.start.line):\(hit.range.start.column)").inserted else { continue }
            let start = hit.range.start
            let length = max(1, hit.range.end.column - start.column)
            let same = JavaNavigationText.sameFile(url, document.url)
            locations.append(Location(
                documentID: same ? document.id : DocumentID(),
                url: url,
                range: hit.range,
                displayName: "\(url.lastPathComponent):\(start.line + 1)",
                usage: Location.UsageInfo(
                    kindLabel: "implementation", isAmbiguous: false,
                    lineText: lineText(in: texts[url], at: start.utf16Offset),
                    matchRange: NSRange(location: start.column, length: length), line: start.line
                )
            ))
        }
        if !implementations.isEmpty {
            // One list in reading order: the implementations sit among the calls of their own file.
            locations.sort {
                let a = ($0.url?.path ?? "", $0.range.start.line, $0.range.start.column)
                let b = ($1.url?.path ?? "", $1.range.start.line, $1.range.start.column)
                return a < b
            }
        }
        switch locations.count {
        case 0: return nil
        case 1: return .single(locations[0])
        default: return .multiple(locations)
        }
    }
}
