import Foundation

/// The resolved references of each source root, stored (`xrefs.idx`) so a search for a symbol reads what a file's
/// identifiers resolved to once, instead of parsing and resolving the file again.
///
/// **A stored answer is used only when it is trusted**, and anything else falls back to resolving the file on demand,
/// so a missing or stale entry costs speed and never correctness. A file's entry is trusted when all of these hold:
/// the root is loaded and not invalidated; an entry exists; its stored stamp equals the file's stamp now; the file is
/// not marked dirty (changed, or depends on something that changed, and not yet re-extracted); and it is not an open
/// buffer with unsaved text. A file that does not parse is stored for its sound members only (`JavaTolerantSource`):
/// the answers inside its damaged ranges are resolved on demand.
///
/// **Ordering contract.** Extraction resolves a file against `JavaIndex`, so a root is synced (`sync`) only after the
/// index has the new declarations of the files that changed. `filesChanged` marks files dirty immediately, before
/// that, which is what keeps stale answers out of results during the gap.
///
/// What goes stale when a file is edited: the file itself (its stamp changed); every file that mentions a name the
/// edit added, removed or changed in the file's declaration surface (`JavaDeclarationSurface`); and, when a supertype
/// list changed, every file of the root (what a member name means below a type cannot be bounded by a name diff).
/// An edit inside method bodies changes the file's own answers and nothing else.
public actor JavaReferenceGraph {
    private struct RootState {
        let directory: URL
        let prefix: String
        let shardURL: URL
        var reader: JavaReferenceGraphShardReader?
        var loaded = false
    }

    /// What one ``sync(root:environment:dependents:)`` did.
    public struct SyncReport: Sendable, Equatable {
        public var extracted = 0
        public var unchanged = 0
        /// Files that could not be stored (they do not parse and could not be repaired, or are too long) and are answered on demand.
        public var unstorable = 0
        /// Files stored with a damaged part (they do not parse): the sound members are stored, the rest is answered on demand.
        public var partial = 0
        public var removed = 0
        public var rounds = 0
        /// Files left dirty because the dependents kept changing past the round limit.
        public var leftDirty = 0
    }

    /// How often a search read a stored answer, and how often it had to resolve the file instead.
    public struct Statistics: Sendable, Equatable {
        public var storedAnswers = 0
        public var fallbacks = 0
    }

    private static let maxRounds = 4
    /// The most dependents of a changed surface one sync re-extracts; the rest stay dirty (answered on demand, never
    /// wrong) until a later sync. A very common name (`run`, `get`) is mentioned by most files of a project.
    private let eagerDependentLimit: Int
    private var counters = Statistics()

    private let paths: JavaIndexPaths
    private let maxConcurrency: Int
    private var roots: [String: RootState] = [:]
    /// Standardized paths whose stored answers must not be used until the next sync re-extracts them.
    private var dirty = Set<String>()
    /// Roots whose every stored answer is distrusted until the next sync.
    private var staleRoots = Set<String>()
    /// Open buffers with text that is not on disk.
    private var overlay = Set<String>()

    public init(paths: JavaIndexPaths = .default(), maxConcurrency: Int = 2, eagerDependentLimit: Int = 400) {
        self.paths = paths
        self.maxConcurrency = max(1, maxConcurrency)
        self.eagerDependentLimit = max(0, eagerDependentLimit)
    }

    // MARK: - Roots

    /// Makes `urls` the roots the graph answers for (shards are read on first use). Other roots are dropped from memory.
    public func attach(roots urls: [URL]) {
        var next: [String: RootState] = [:]
        for url in urls {
            let directory = url.standardizedFileURL
            let key = directory.path
            next[key] = roots[key] ?? RootState(
                directory: directory, prefix: key.hasSuffix("/") ? key : key + "/", shardURL: paths.projectReferenceGraphShard(for: directory))
        }
        roots = next
    }

    // MARK: - Staleness

    /// Marks files that changed on disk as untrusted right away; call it from the file watcher before anything is
    /// re-resolved. A directory (no extension) was added, removed or renamed: its files are unknown, so the root is stale.
    ///
    /// With `dependents`, the files that mention what the change adds, removes or alters in the file's declarations are
    /// distrusted at once as well, and the whole root when a type that already existed changed its supertypes. Without
    /// it only the changed file is, and the next sync works the rest out.
    public func filesChanged(
        _ urls: [URL], dependents: @Sendable (_ names: Set<String>, _ roots: [URL]) async -> [URL] = { _, _ in [] }
    ) async {
        for url in urls {
            let standardized = url.standardizedFileURL
            if standardized.pathExtension == "java" {
                dirty.insert(standardized.path)
                await distrustDependents(of: standardized, dependents: dependents)
            } else if standardized.pathExtension.isEmpty {
                for (key, state) in roots where standardized.path.hasPrefix(state.prefix) || standardized.path == key {
                    staleRoots.insert(key)
                }
            }
        }
    }

    private func distrustDependents(
        of file: URL, dependents: @Sendable (Set<String>, [URL]) async -> [URL]
    ) async {
        let path = file.path
        guard let key = roots.keys.first(where: { path.hasPrefix(roots[$0]!.prefix) }), let state = roots[key] else { return }
        let relative = String(path.dropFirst(state.prefix.count))
        let reader = loadedReader(forKey: key)
        let old = reader?.fileIndex(forRelativePath: relative).flatMap { reader?.references(ofFile: $0) }
        var names = old?.declaredNames ?? []
        if let text = try? String(contentsOf: file, encoding: .utf8), let tree = JavaSyntaxParser().parse(text) {
            let surface = JavaDeclarationSurface.of(JavaSourceStubBuilder.build(tree: tree, url: file))
            if let old, old.surfaceHash == surface.surfaceHash { return }
            names = JavaFileReferences(
                references: [], declarations: surface.declarations, surfaceHash: surface.surfaceHash, hierarchyHash: surface.hierarchyHash,
                hierarchy: surface.hierarchy).changedNames(from: old)
            if let old, old.hierarchyHash != surface.hierarchyHash {
                let moved = JavaFileReferences(
                    references: [], declarations: [:], surfaceHash: 0, hierarchyHash: surface.hierarchyHash, hierarchy: surface.hierarchy)
                if moved.hierarchyMoved(from: old) {
                    staleRoots.insert(key)
                    return
                }
            }
        }
        guard !names.isEmpty else { return }
        for dependent in await dependents(names, [state.directory]) { dirty.insert(dependent.standardizedFileURL.path) }
    }

    /// Distrusts every stored answer (the classpath, the JDK or the module model changed).
    public func invalidateAll() {
        staleRoots.formUnion(roots.keys)
    }

    /// An open buffer holds text that is not on disk: its stored answers describe other text.
    public func setOverlay(_ url: URL) { overlay.insert(url.standardizedFileURL.path) }
    public func removeOverlay(_ url: URL) { overlay.remove(url.standardizedFileURL.path) }
    public func removeAllOverlays() { overlay.removeAll() }

    // MARK: - Queries

    /// The usages of `id` in `file` from the stored answers, or `nil` when the file is not trusted (the caller resolves
    /// it on demand). `text` is read only when the file has something to report.
    ///
    /// `openText` is what an editor holds for the file, if anything (never the disk). When there is such text, its hash
    /// must equal the one the answers were resolved from, so unsaved edits are never answered from the saved text.
    ///
    /// A file with a damaged part (it did not parse) is answered from the stored answers outside that part, plus
    /// `resolveDamaged(ranges)`, which resolves the file on demand and returns the usages inside `ranges`. Without it,
    /// such a file is not answered here (`nil`).
    func storedUsages(
        of id: JavaSymbolID, in file: URL, openText: @Sendable () async -> String? = { nil }, text: @Sendable () async -> String?,
        resolveDamaged: (@Sendable (_ ranges: [Range<Int>]) async -> [JavaUsage])? = nil
    ) async -> [JavaUsage]? {
        let usages = await lookUp(id, in: file, openText: openText, text: text, resolveDamaged: resolveDamaged)
        if usages == nil { counters.fallbacks += 1 } else { counters.storedAnswers += 1 }
        return usages
    }

    public func statistics() -> Statistics { counters }
    public func resetStatistics() { counters = Statistics() }

    private func lookUp(
        _ id: JavaSymbolID, in file: URL, openText: @Sendable () async -> String?, text: @Sendable () async -> String?,
        resolveDamaged: (@Sendable ([Range<Int>]) async -> [JavaUsage])?
    ) async -> [JavaUsage]? {
        guard let key = JavaSymbolKey.key(for: id), let located = trustedEntry(of: file) else { return nil }
        if let open = await openText(), JavaContentHash.of(open) != located.reader.files[located.index].contentHash { return nil }
        let ambiguous = JavaSymbolKey.ambiguousKey(for: id)
        let damagedFile = located.reader.files[located.index].damagedCount > 0
        if damagedFile, resolveDamaged == nil { return nil }
        guard damagedFile || located.reader.file(located.index, references: key)
                || (ambiguous.map { located.reader.file(located.index, references: $0) } ?? false) else {
            return []
        }
        guard let references = located.reader.references(ofFile: located.index), let source = await text() else { return nil }
        let stored = references.usages(of: id, locator: JavaUsageLocator(url: file.standardizedFileURL, text: source))
        guard references.isDamaged, let resolveDamaged else { return stored }
        // The stored answers never reach into the damaged part (nothing was stored there); that part is resolved now.
        var found: [Range<Int>: JavaUsage] = [:]
        for usage in stored where found[usage.byteRange] == nil { found[usage.byteRange] = usage }
        for usage in await resolveDamaged(references.damaged) where found[usage.byteRange] == nil { found[usage.byteRange] = usage }
        return found.values.sorted { $0.byteRange.lowerBound < $1.byteRange.lowerBound }
    }

    /// Whether `file`'s stored answers would be used for a search now.
    public func isTrusted(_ file: URL) -> Bool { trustedEntry(of: file) != nil }

    private func trustedEntry(of file: URL) -> (reader: JavaReferenceGraphShardReader, index: Int)? {
        let standardized = file.standardizedFileURL
        let path = standardized.path
        guard !dirty.contains(path), !overlay.contains(path) else { return nil }
        guard let key = roots.keys.first(where: { path.hasPrefix(roots[$0]!.prefix) }), !staleRoots.contains(key) else { return nil }
        guard let reader = loadedReader(forKey: key) else { return nil }
        let relative = String(path.dropFirst(roots[key]!.prefix.count))
        guard let index = reader.fileIndex(forRelativePath: relative),
              let stamp = JavaStamp(url: standardized), stamp == reader.files[index].stamp else { return nil }
        return (reader, index)
    }

    private func loadedReader(forKey key: String) -> JavaReferenceGraphShardReader? {
        guard var state = roots[key] else { return nil }
        if !state.loaded {
            state.reader = try? JavaReferenceGraphShardReader(url: state.shardURL)
            state.loaded = true
            roots[key] = state
        }
        return state.reader
    }

    // MARK: - Syncing

    /// Brings `root`'s shard up to date: extracts the files whose stamp changed, that are dirty or new, and the files
    /// that depend on what changed, then writes the shard atomically. `dependents(names, roots)` returns the files that
    /// mention any of `names` (the name index answers it). Call it after the index has the changed files' declarations.
    @discardableResult
    public func sync(
        root: URL, environment: JavaReferenceEnvironment,
        dependents: @Sendable (_ names: Set<String>, _ roots: [URL]) async -> [URL]
    ) async -> SyncReport {
        let directory = root.standardizedFileURL
        let key = directory.path
        if roots[key] == nil { attach(roots: Array(roots.values.map(\.directory)) + [directory]) }
        guard let state = roots[key], let scanned = JavaSourceStampScan.javaFiles(in: directory) else { return SyncReport() }
        let prefix = state.prefix
        let reader = loadedReader(forKey: key)
        let wholeRootStale = staleRoots.contains(key)
        var report = SyncReport()

        var current: [String: JavaStamp] = [:]
        for (relative, stamp) in scanned { current[relative] = stamp }
        var oldIndex: [String: Int] = [:]
        if let reader { for (index, file) in reader.files.enumerated() { oldIndex[file.relativePath] = index } }

        enum Slot { case kept(Int), fresh(JavaFileReferences) }
        var slots: [String: Slot] = [:]
        var pending = Set<String>()
        for (relative, stamp) in current {
            if !wholeRootStale, let index = oldIndex[relative], let reader, reader.files[index].stamp == stamp, !dirty.contains(prefix + relative) {
                slots[relative] = .kept(index)
            } else {
                pending.insert(relative)
            }
        }
        var changedNames = Set<String>()
        var removedAny = false
        for (relative, index) in oldIndex where current[relative] == nil {
            removedAny = true
            report.removed += 1
            if let old = reader?.references(ofFile: index) { changedNames.formUnion(old.declaredNames) }
        }

        func previous(_ relative: String) -> JavaFileReferences? {
            switch slots[relative] {
            case .fresh(let value)?: return value
            case .kept(let index)?: return reader?.references(ofFile: index)
            case nil: return oldIndex[relative].flatMap { reader?.references(ofFile: $0) }
            }
        }

        var extractedThisSync = Set<String>()
        var deferred = Set<String>()
        var rounds = 0
        // A deleted file changes what its names mean everywhere they are mentioned, even if no file was edited.
        /// Queues the kept files that mention `names` for extraction, up to the eager limit; the rest are marked dirty and
        /// left for a later sync (they are answered on demand meanwhile, and left out of the shard).
        func queue(_ files: [URL]) {
            var found: [String] = []
            for file in files {
                let path = file.standardizedFileURL.path
                guard path.hasPrefix(prefix) else { continue }
                let relative = String(path.dropFirst(prefix.count))
                if case .kept? = slots[relative], !extractedThisSync.contains(relative), !pending.contains(relative) { found.append(relative) }
            }
            found.sort()
            for relative in found.prefix(max(0, eagerDependentLimit - pending.count)) { pending.insert(relative) }
            for relative in found.dropFirst(max(0, eagerDependentLimit - pending.count)) where !pending.contains(relative) {
                dirty.insert(prefix + relative)
                deferred.insert(relative)
            }
        }
        if !changedNames.isEmpty {
            queue(await dependents(changedNames, [directory]))
            changedNames.removeAll()
        }
        while !pending.isEmpty, rounds < Self.maxRounds {
            rounds += 1
            let batch = pending.sorted()
            pending = []
            let results = await extract(batch, directory: directory, environment: environment)
            var hierarchyChanged = false
            for relative in batch {
                let result = results[relative] ?? nil
                let old = previous(relative)
                extractedThisSync.insert(relative)
                dirty.remove(prefix + relative)
                if let result {
                    slots[relative] = .fresh(result)
                    report.extracted += 1
                    if result.isDamaged { report.partial += 1 }
                    if let old {
                        if old.surfaceHash != result.surfaceHash { changedNames.formUnion(result.changedNames(from: old)) }
                        if old.hierarchyHash != result.hierarchyHash, result.hierarchyMoved(from: old) { hierarchyChanged = true }
                    } else {
                        changedNames.formUnion(result.declaredNames)
                    }
                } else {
                    // Not storable (broken, too long, cancelled): no entry, so it is answered on demand, and whatever
                    // it used to declare may now be wrong for the files that mention it.
                    slots[relative] = nil
                    report.unstorable += 1
                    if let old { changedNames.formUnion(old.declaredNames) }
                }
            }
            if hierarchyChanged {
                pending = Set(slots.compactMap { relative, slot -> String? in
                    if case .kept = slot, !extractedThisSync.contains(relative) { return relative }
                    return nil
                })
                changedNames.removeAll()
            } else if !changedNames.isEmpty {
                let files = await dependents(changedNames, [directory])
                changedNames.removeAll()
                queue(files)
            }
            if Task.isCancelled { break }
        }
        report.rounds = rounds
        if !pending.isEmpty {
            // The dependents kept moving: distrust what has not been re-extracted until the next sync.
            for relative in pending { dirty.insert(prefix + relative) }
        }
        let left = pending.union(deferred)
        report.leftDirty = left.count
        report.unchanged = slots.values.reduce(0) { count, slot in
            if case .kept = slot { return count + 1 }
            return count
        } - left.count

        let changed = report.extracted > 0 || report.unstorable > 0 || removedAny
        if changed || reader == nil {
            var entries: [JavaReferenceGraphEntry] = []
            entries.reserveCapacity(slots.count)
            for relative in slots.keys.sorted() {
                guard let stamp = current[relative] else { continue }
                switch slots[relative] {
                case .fresh(let value)?:
                    entries.append(JavaReferenceGraphEntry(relativePath: relative, stamp: stamp, references: value))
                case .kept(let index)?:
                    // A file that still has to be re-extracted is left out: its old entry matches its stamp, so after a
                    // restart it would be trusted though what it depends on has moved.
                    if dirty.contains(prefix + relative) { continue }
                    if let value = reader?.references(ofFile: index) {
                        entries.append(JavaReferenceGraphEntry(relativePath: relative, stamp: stamp, references: value))
                    }
                case nil:
                    break
                }
            }
            paths.ensureDirectoryExists()
            if (try? JavaReferenceGraphShardWriter().write(entries, to: state.shardURL)) != nil {
                var updated = state
                updated.reader = try? JavaReferenceGraphShardReader(url: state.shardURL)
                updated.loaded = true
                roots[key] = updated
            }
        }
        if wholeRootStale, left.isEmpty { staleRoots.remove(key) }
        return report
    }

    /// Extracts `relativePaths` of `directory` from disk, a few at a time. A value of `nil` means the file is not storable.
    private func extract(
        _ relativePaths: [String], directory: URL, environment: JavaReferenceEnvironment
    ) async -> [String: JavaFileReferences?] {
        let limit = maxConcurrency
        return await withTaskGroup(of: (String, JavaFileReferences?).self) { group in
            var iterator = relativePaths.makeIterator()
            var running = 0
            func addNext() {
                guard let relative = iterator.next() else { return }
                running += 1
                let url = directory.appendingPathComponent(relative)
                group.addTask {
                    guard !Task.isCancelled, let text = try? String(contentsOf: url, encoding: .utf8) else { return (relative, nil) }
                    return (relative, await JavaFileReferenceExtractor.extract(source: text, url: url.standardizedFileURL, environment: environment))
                }
            }
            for _ in 0..<limit { addNext() }
            var results: [String: JavaFileReferences?] = [:]
            while running > 0, let (relative, value) = await group.next() {
                running -= 1
                results[relative] = .some(value)
                addNext()
            }
            return results
        }
    }
}

extension JavaReferenceGraphShardReader {
    /// Whether `file` (an index into ``files``) references `symbol`, by binary search of the symbol's sorted posting list.
    func file(_ file: Int, references symbol: String) -> Bool {
        let ids = fileIDs(referencing: symbol)
        var low = 0
        var high = ids.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if ids[mid] == file { return true }
            if ids[mid] < file { low = mid + 1 } else { high = mid - 1 }
        }
        return false
    }
}
