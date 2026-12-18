import Foundation
import Observation

struct IDEFileNode: Identifiable, Hashable {
    let id: String
    let url: URL
    let name: String
    let isDirectory: Bool
    var children: [IDEFileNode]?
    var isExpanded: Bool
    /// Overrides `name` in the Explorer, e.g. a dotted package name when packages are flattened.
    var displayName: String?
    /// A build output (`build/`, `out/`, `target/` next to a build file, or `.gradle`). Shown dimmed,
    /// or hidden when the Explorer's "Show Excluded Files" is off.
    var isExcluded: Bool
    /// A symlinked folder, or a folder under one. Its children are read only while it is expanded, so a
    /// link to a huge tree or to one of its own ancestors is never walked.
    var isLinked: Bool

    init(
        url: URL,
        isDirectory: Bool,
        children: [IDEFileNode]? = nil,
        isExpanded: Bool = false,
        displayName: String? = nil,
        isExcluded: Bool = false,
        isLinked: Bool = false
    ) {
        self.id = url.path
        self.url = url
        self.name = url.lastPathComponent
        self.isDirectory = isDirectory
        self.children = children
        self.isExpanded = isExpanded
        self.displayName = displayName
        self.isExcluded = isExcluded
        self.isLinked = isLinked
    }
}

@MainActor
@Observable
final class IDEProjectModel {
    private(set) var rootURL: URL?
    private(set) var rootNode: IDEFileNode?
    var expandedPaths: Set<String> = []
    /// The project folder was deleted or moved out from under the open window.
    private(set) var isRootMissing = false
    @ObservationIgnored private var generation = 0
    /// Orders overlapping refreshes (F12). Each `refresh` takes the next number before it reads the
    /// disk; a listing is applied only if no newer read of the same directory was applied first, so
    /// a slow older listing cannot put back what a newer one already removed.
    @ObservationIgnored private var refreshSequence = 0
    @ObservationIgnored private var appliedListingSequence: [String: Int] = [:]
    @ObservationIgnored private var appliedRebuildSequence = 0
    /// Tests only: runs between a refresh's disk read and its splice, to hold one refresh back
    /// while another completes. Never set in the app.
    @ObservationIgnored var refreshHookForTesting: (@MainActor (Int) async -> Void)?
    /// The Explorer row highlighted as current (last clicked, or the revealed file).
    var selectedPath: String?
    /// Document IDs the Explorer already revealed on activation (`shouldAutoReveal`).
    @ObservationIgnored private var autoRevealedDocumentIDs = Set<UUID>()
    private(set) var revealRequest: RevealRequest?
    /// Row currently showing the inline rename field.
    var renamingPath: String?
    /// A just-created placeholder file/folder awaiting its real name. Cancelling the rename deletes it.
    var pendingCreationPath: String?

    /// Asks the tree to scroll `path` into view. A fresh `token` per request lets the same file be
    /// revealed twice in a row.
    struct RevealRequest: Equatable {
        let path: String
        let centered: Bool
        let token = UUID()
    }

    /// Directory names skipped when building the sidebar tree and the Go to File index. Kept local
    /// rather than shared with `ProjectSearchEngine`'s `FileEnumerationPolicy` so the Explorer and
    /// Go to File agree on exactly one list.
    nonisolated static let ignoredDirectoryNames: Set<String> = [
        ".git", ".build", "node_modules", "DerivedData", ".swiftpm", "Pods", ".cursor"
    ]

    nonisolated static let buildOutputNames: Set<String> = ["build", "out", "target"]
    nonisolated private static let buildMarkers = [
        "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", "pom.xml"
    ]
    /// Dot-folders the Explorer lists (dimmed) although other dotfiles stay hidden.
    nonisolated private static let visibleHiddenNames: Set<String> = [".gradle"]

    /// `build`/`out`/`target` directly under a Gradle or Maven project.
    nonisolated static func isBuildOutput(name: String, parentPath: String) -> Bool {
        guard buildOutputNames.contains(name) else { return false }
        return buildMarkers.contains { FileManager.default.fileExists(atPath: parentPath + "/" + $0) }
    }

    /// Directories the Explorer marks as excluded: build outputs and Gradle's `.gradle` cache.
    nonisolated static func isExcludedDirectory(name: String, parentPath: String) -> Bool {
        visibleHiddenNames.contains(name) || isBuildOutput(name: name, parentPath: parentPath)
    }

    nonisolated private static func isListed(_ name: String) -> Bool {
        guard !ignoredDirectoryNames.contains(name) else { return false }
        return !name.hasPrefix(".") || visibleHiddenNames.contains(name)
    }

    /// Directories walked synchronously by `setRoot` before first paint. The root listing is
    /// always included, so the sidebar's top level is there immediately; past this budget the
    /// rest completes detached. A handful of levels covers a small tree in one turn. A large
    /// repo used to spend the open on a couple of hundred listings. Tests lower it to force
    /// the detached fill, and raise it when they need the whole tree before `setRoot` returns.
    nonisolated(unsafe) static var maxSyncBuildDirectories = 12

    /// Names the folder without reading it: no listing, tree or generation change. For a window-less
    /// presentation host (`IDEWorkspace(presenting:)`) that only says which project it stands for;
    /// the Explorer never shows it.
    func setRootWithoutTree(_ url: URL?) {
        rootURL = url
    }

    func setRoot(_ url: URL?) {
        rootURL = url
        generation += 1
        appliedListingSequence = [:]
        appliedRebuildSequence = 0
        autoRevealedDocumentIDs = []
        isRootMissing = false
        if let url {
            // The root level always paints synchronously (one directory read); deeper levels
            // continue while the sync budget lasts, then the detached fill completes them
            // through the standard refresh protocol (sequence guards + retry included).
            var remaining = Self.maxSyncBuildDirectories
            var truncated = false
            rootNode = Self.buildNode(
                at: url,
                isDirectory: true,
                remaining: &remaining,
                truncated: &truncated,
                isRootLevel: true,
                expanded: []
            )
            expandedPaths.insert(url.path)
            if truncated {
                Task { await refresh(directories: Set(allDirectoryPaths())) }
            }
        } else {
            rootNode = nil
            expandedPaths = []
        }
    }

    /// Resolves a security-scoped project bookmark and starts access. `nil` when there is no
    /// bookmark or it can no longer be resolved. Does not update the model -- callers that also
    /// need Java/terminal side effects should pass the result through `IDEWorkspace`'s project-root
    /// path instead of `setRoot` alone.
    func rootURL(from bookmarkData: Data?) -> URL? {
        guard let bookmarkData else { return nil }
        var isStale = false
        // An unsandboxed build (`swift run`) can't create or resolve a security-scoped bookmark,
        // so fall back to a plain one instead of dropping the project.
        let url = (try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )) ?? (try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ))
        guard let url else { return nil }
        // Access is needed only for the existence check; the workspace holds it once it applies the
        // root (`IDESecurityScopedAccess`), so this start is balanced here.
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started { url.stopAccessingSecurityScopedResource() }
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func restoreRoot(from bookmarkData: Data?) {
        setRoot(rootURL(from: bookmarkData))
    }

    func makeBookmarkData() -> Data? {
        guard let rootURL else { return nil }
        return (try? rootURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )) ?? (try? rootURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ))
    }

    /// Folders the user marked as excluded, as node paths. Applied when the tree is drawn, not stored in
    /// the nodes, so marking one doesn't rebuild anything.
    var userExcludedPaths: Set<String> = []

    func toggleExpanded(_ node: IDEFileNode) {
        guard node.isDirectory else { return }
        if expandedPaths.contains(node.id) {
            expandedPaths.remove(node.id)
        } else {
            expandedPaths.insert(node.id)
            loadLinkedFolders([node.id])
        }
    }

    /// Reads linked folders among `paths` as they are expanded. Reading again on every expansion is what
    /// keeps them current: the project watcher sees nothing outside the project.
    private func loadLinkedFolders(_ paths: some Sequence<String>) {
        let linked = Set(paths.filter { node(at: $0)?.isLinked == true })
        guard !linked.isEmpty else { return }
        Task { await refresh(directories: linked) }
    }

    func isExpanded(_ node: IDEFileNode) -> Bool {
        expandedPaths.contains(node.id)
    }

    /// Expands every directory in the tree. The project root stays open.
    func expandAll() {
        guard let rootNode else { return }
        expandedPaths = Self.allDirectoryPaths(in: rootNode)
    }

    /// Collapses every folder except the project root.
    func collapseAll() {
        guard let rootURL else { return }
        expandedPaths = [rootURL.path]
    }

    /// Every directory path in the current tree, including the project root.
    func allDirectoryPaths() -> Set<String> {
        guard let rootNode else { return [] }
        return Self.allDirectoryPaths(in: rootNode)
    }

    /// Expands every ancestor from the project root down to `url` so the Explorer shows that
    /// folder. No-op when no project is open or `url` sits outside the root.
    ///
    /// With Flatten Packages the packages below a source root are sibling rows, so expanding
    /// the whole filesystem chain would also open ancestor packages (revealing a file in
    /// `com.balatro.api` would expand `com.balatro`). In that mode only the chain down to the
    /// source root plus the target's own folder are expanded.
    func reveal(url: URL, flattenPackages: Bool = false, sourceRootPaths: Set<String> = []) {
        guard let rootURL else { return }
        let root = rootURL.standardizedFileURL
        let target = url.standardizedFileURL
        let rootPath = root.path
        let targetPath = target.path
        guard targetPath == rootPath || targetPath.hasPrefix(rootPath + "/") else { return }

        var current = root
        var ancestors = [current.path]
        let relative = targetPath.dropFirst(rootPath.count)
        for component in relative.split(separator: "/") where !component.isEmpty {
            current.appendPathComponent(String(component))
            ancestors.append(current.path)
        }
        var visible = ancestors
        if flattenPackages {
            // The tree lookup can miss when the tree is stale (or spells a symlinked
            // path differently); the disk stat then decides whether the target is a folder.
            let targetIsDirectory: Bool
            if let node = node(at: targetPath) {
                targetIsDirectory = node.isDirectory
            } else {
                targetIsDirectory = (try? target.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
            if let flattened = Self.flattenedRevealPaths(
                ancestors: ancestors,
                targetIsDirectory: targetIsDirectory,
                sourceRootPaths: sourceRootPaths
            ) {
                visible = flattened
            }
        }
        // Every write notifies observers (and re-renders the Explorer), even when nothing changes.
        // Revealing an already-visible file is the common case, so only write when a path is new.
        let missing = visible.filter { !expandedPaths.contains($0) }
        if !missing.isEmpty {
            expandedPaths.formUnion(missing)
            loadLinkedFolders(missing)
        }
    }

    /// The ancestors `reveal` must expand when packages are flattened: the chain from the
    /// project root through the outermost source root (the only one that flattens, since
    /// everything below it becomes sibling package rows), plus the target's own folder —
    /// a file's parent directory, a directory itself. Directories between the source root
    /// and that folder are sibling package rows, not visual ancestors, so they stay as
    /// they are. `nil` when no ancestor is a source root and the full chain applies.
    private static func flattenedRevealPaths(
        ancestors: [String],
        targetIsDirectory: Bool,
        sourceRootPaths: Set<String>
    ) -> [String]? {
        guard let sourceIndex = ancestors.firstIndex(where: {
            IDEFlattenedPackages.isSourceRoot(URL(fileURLWithPath: $0), sourceRootPaths: sourceRootPaths)
        }) else { return nil }
        var visible = Array(ancestors[...sourceIndex])
        if ancestors.count >= 2, !targetIsDirectory {
            let parent = ancestors[ancestors.count - 2]
            if parent != visible.last {
                visible.append(parent)
            }
        }
        if let last = ancestors.last, visible.last != last {
            visible.append(last)
        }
        return visible
    }

    // MARK: - Live refresh

    /// More changed directories than this in one batch (`git checkout`, `gradle clean`) is cheaper
    /// to handle as a full rebuild than as many single-directory splices.
    private static let fullRebuildThreshold = 200

    /// Re-lists `directories` (paths that changed on disk) and splices the result into the tree.
    /// Unchanged child nodes are kept as-is, so expansion, selection and scroll position survive.
    func applyChanges(in directories: Set<String>) {
        Task { await refresh(directories: directories) }
    }

    /// Same as `applyChanges(in:)` but suspends until the tree reflects the result, so a caller
    /// that just created or renamed an item can rely on its row existing afterwards.
    func refresh(directories: Set<String>) async {
        guard let rootURL, !directories.isEmpty else { return }
        let generation = self.generation
        refreshSequence += 1
        let sequence = refreshSequence
        let rootPath = rootURL.path
        let rebuildEverything = directories.count > Self.fullRebuildThreshold
        let knownChildren = directories.reduce(into: [String: [String: EntryKind]]()) { result, path in
            if let node = node(at: path), let children = node.children {
                result[path] = Dictionary(uniqueKeysWithValues: children.map {
                    ($0.id, EntryKind(isDirectory: $0.isDirectory, isLinked: $0.isLinked))
                })
            }
        }
        // A changed directory that is gone is listed as its nearest ancestor, so those count too.
        var linkedDirectories: Set<String> = []
        for path in directories {
            var current = path
            while current.count > rootPath.count {
                if node(at: current)?.isLinked == true { linkedDirectories.insert(current) }
                current = (current as NSString).deletingLastPathComponent
            }
        }
        let linked = linkedDirectories
        let expanded = expandedPaths

        let outcome = await Task.detached(priority: .utility) { () -> RefreshOutcome in
            guard FileManager.default.fileExists(atPath: rootPath) else { return .rootMissing }
            if rebuildEverything {
                return .rebuilt(Self.buildNode(at: URL(fileURLWithPath: rootPath), isDirectory: true, expanded: expanded))
            }
            var listings: [DirectoryListing] = []
            var seen: Set<String> = []
            for path in directories {
                let directory = Self.nearestExistingDirectory(from: path, root: rootPath)
                guard seen.insert(directory).inserted else { continue }
                let known = knownChildren[directory] ?? [:]
                if let listing = Self.listDirectory(directory, known: known, isLinked: linked.contains(directory), expanded: expanded) {
                    listings.append(listing)
                }
            }
            return .listings(listings)
        }.value
        await refreshHookForTesting?(sequence)
        guard self.generation == generation else { return }
        if apply(outcome, sequence: sequence) == .retry {
            // Part of what was read is older than something already applied and cannot be told apart
            // from the rest: read it again.
            await refresh(directories: directories)
        }
    }

    private enum RefreshOutcome: Sendable {
        case rootMissing
        case rebuilt(IDEFileNode?)
        case listings([DirectoryListing])
    }

    /// One directory's fresh listing. `node` is nil for children that already exist unchanged.
    private struct DirectoryListing: Sendable {
        struct Entry: Sendable {
            let id: String
            let node: IDEFileNode?
        }

        let path: String
        let entries: [Entry]
    }

    private enum ApplyResult { case done, retry }

    @discardableResult
    private func apply(_ outcome: RefreshOutcome, sequence: Int) -> ApplyResult {
        switch outcome {
        case .rootMissing:
            rootNode = nil
            isRootMissing = true
            expandedPaths = []
        case .rebuilt(let node):
            // A full tree read older than a newer rebuild is dropped; older than a newer splice it is
            // read again, since its other directories may still be news.
            guard sequence > appliedRebuildSequence else { return .done }
            if appliedListingSequence.values.contains(where: { $0 > sequence }) { return .retry }
            rootNode = node
            isRootMissing = false
            appliedRebuildSequence = sequence
            appliedListingSequence = [:]
            pruneExpandedPaths()
        case .listings(let listings):
            isRootMissing = false
            for listing in listings {
                // Newer information about this directory is already in the tree.
                guard sequence > appliedRebuildSequence,
                      sequence >= (appliedListingSequence[listing.path] ?? 0) else { continue }
                splice(listing)
                appliedListingSequence[listing.path] = sequence
            }
        }
        return .done
    }

    private func splice(_ listing: DirectoryListing) {
        guard var root = rootNode, let existing = node(at: listing.path, in: root)?.children else { return }
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        let merged = listing.entries.compactMap { entry in entry.node ?? existingByID[entry.id] }
        let unchanged = listing.entries.allSatisfy { $0.node == nil } && merged.map(\.id) == existing.map(\.id)
        guard !unchanged else { return }
        let removed = Set(existing.map(\.id)).subtracting(merged.map(\.id))
        replaceChildren(of: listing.path, with: merged, in: &root)
        for id in removed { removeExpanded(under: id) }
    }

    private func replaceChildren(of path: String, with children: [IDEFileNode], in root: inout IDEFileNode) {
        _ = Self.mutate(&root, path: path) { $0.children = children }
        rootNode = root
    }

    func removeExpanded(under id: String) {
        expandedPaths = expandedPaths.filter { $0 != id && !$0.hasPrefix(id + "/") }
    }

    private func pruneExpandedPaths() {
        guard let rootNode else { return }
        var live: Set<String> = []
        func walk(_ node: IDEFileNode) {
            guard node.isDirectory else { return }
            live.insert(node.id)
            node.children?.forEach(walk)
        }
        walk(rootNode)
        expandedPaths = expandedPaths.intersection(live)
    }

    /// Moves state keyed by path (expansion, selection) from `old` to `new` after a rename.
    func didMove(from old: String, to new: String) {
        func remap(_ path: String) -> String {
            if path == old { return new }
            if path.hasPrefix(old + "/") { return new + path.dropFirst(old.count) }
            return path
        }
        expandedPaths = Set(expandedPaths.map(remap))
        selectedPath = selectedPath.map(remap)
    }

    func node(at path: String) -> IDEFileNode? {
        guard let rootNode else { return nil }
        return node(at: path, in: rootNode)
    }

    private func node(at path: String, in node: IDEFileNode) -> IDEFileNode? {
        if node.id == path { return node }
        // The plain prefix test first: it allocates nothing and turns away almost every sibling,
        // and this runs on the main actor for each changed path and each of its ancestors.
        guard path.hasPrefix(node.id), path.hasPrefix(node.id + "/") else { return nil }
        for child in node.children ?? [] {
            if let found = self.node(at: path, in: child) { return found }
        }
        return nil
    }

    nonisolated private static func mutate(_ node: inout IDEFileNode, path: String, _ body: (inout IDEFileNode) -> Void) -> Bool {
        if node.id == path {
            body(&node)
            return true
        }
        guard path.hasPrefix(node.id), path.hasPrefix(node.id + "/"), var children = node.children else { return false }
        for index in children.indices where mutate(&children[index], path: path, body) {
            node.children = children
            return true
        }
        return false
    }

    nonisolated private static func nearestExistingDirectory(from path: String, root: String) -> String {
        var current = path
        var isDirectory: ObjCBool = false
        while current.count > root.count {
            if FileManager.default.fileExists(atPath: current, isDirectory: &isDirectory), isDirectory.boolValue {
                return current
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return root
    }

    /// One level of `directory` as the Explorer lists it: hidden and ignored names skipped, folders
    /// first, then case-insensitive by name. `nil` when the folder can't be read.
    nonisolated static func visibleEntries(
        of directory: URL,
        includingExcluded: Bool = false,
        isLinked: Bool = false
    ) -> [Entry]? {
        // A listing does not follow a link given as the directory itself: the entries come from the
        // target, then each row is keyed by the path the user browses. FileManager also spells one
        // folder both `/var` and `/private/var`, so every row uses the directory's own spelling.
        // Otherwise `node(at:)` misses the row and expanding a link never reads it.
        let resolved = directory.resolvingSymlinksInPath()
        let followsLink = isLinked || resolved.path != directory.path
        let listed = followsLink ? resolved : directory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: listed,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return nil
        }
        let parentPath = directory.path
        return entries.compactMap { entry -> Entry? in
            let name = entry.lastPathComponent
            guard isListed(name) else { return nil }
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isSymlink = values?.isSymbolicLink == true
            var isDirectory = values?.isDirectory == true
            if isSymlink {
                var target: ObjCBool = false
                isDirectory = FileManager.default.fileExists(atPath: entry.path, isDirectory: &target) && target.boolValue
            }
            let excluded = isDirectory && isExcludedDirectory(name: name, parentPath: parentPath)
            if excluded, !includingExcluded { return nil }
            return Entry(
                url: directory.appendingPathComponent(name),
                isDirectory: isDirectory,
                isExcluded: excluded,
                isLinked: isDirectory && (isLinked || isSymlink)
            )
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.url.lastPathComponent.localizedCaseInsensitiveCompare(rhs.url.lastPathComponent) == .orderedAscending
        }
    }

    struct Entry {
        let url: URL
        let isDirectory: Bool
        let isExcluded: Bool
        let isLinked: Bool
    }

    private struct EntryKind: Equatable, Sendable {
        let isDirectory: Bool
        let isLinked: Bool
    }

    /// One level of `path`, filtered and sorted like `buildNode`. Children whose id and kind match
    /// `known` are returned without a node so the caller keeps its existing subtree.
    nonisolated private static func listDirectory(
        _ path: String,
        known: [String: EntryKind],
        isLinked: Bool,
        expanded: Set<String>
    ) -> DirectoryListing? {
        guard let visible = visibleEntries(of: URL(fileURLWithPath: path), includingExcluded: true, isLinked: isLinked) else { return nil }
        let listed = visible.map { item -> DirectoryListing.Entry in
            let id = item.url.path
            if known[id] == EntryKind(isDirectory: item.isDirectory, isLinked: item.isLinked) { return .init(id: id, node: nil) }
            let node = buildNode(
                at: item.url, isDirectory: item.isDirectory, isExcluded: item.isExcluded,
                isLinked: item.isLinked, expanded: expanded)
            return .init(id: id, node: node)
        }
        return DirectoryListing(path: path, entries: listed)
    }

    /// Expands the ancestors of `url`, selects its row, and asks the tree to scroll to it.
    /// `centered` is for an explicit user request; automatic follow scrolls minimally.
    func revealAndSelect(url: URL, centered: Bool, flattenPackages: Bool = false, sourceRootPaths: Set<String> = []) {
        reveal(url: url, flattenPackages: flattenPackages, sourceRootPaths: sourceRootPaths)
        guard let rootURL else { return }
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootURL.path + "/") else { return }
        selectedPath = path
        revealRequest = RevealRequest(path: path, centered: centered)
    }

    /// Whether activating `documentID` auto-reveals it in the Explorer. The first activation
    /// (a fresh open) always reveals; later ones (reselecting an already-open tab) reveal
    /// only when `revealReselected` is set, so a collapsed package stays collapsed by
    /// default. Closing a document forgets it (`forgetAutoRevealed`), so reopening reveals.
    func shouldAutoReveal(documentID: UUID, revealReselected: Bool) -> Bool {
        if autoRevealedDocumentIDs.contains(documentID) { return revealReselected }
        autoRevealedDocumentIDs.insert(documentID)
        return true
    }

    /// A closed document reveals again when reopened.
    func forgetAutoRevealed(documentID: UUID) {
        autoRevealedDocumentIDs.remove(documentID)
    }

    /// Scrolls `path` into view without changing expansion or selection (keyboard navigation).
    func requestScroll(to path: String) {
        revealRequest = RevealRequest(path: path, centered: false)
    }

    nonisolated private static func allDirectoryPaths(in node: IDEFileNode) -> Set<String> {
        var paths = Set<String>()
        func walk(_ node: IDEFileNode) {
            guard node.isDirectory, !(node.isLinked && node.children?.isEmpty != false) else { return }
            paths.insert(node.id)
            node.children?.forEach(walk)
        }
        walk(node)
        return paths
    }

    nonisolated private static func buildNode(
        at url: URL,
        isDirectory: Bool,
        isExcluded: Bool = false,
        isLinked: Bool = false,
        expanded: Set<String>
    ) -> IDEFileNode? {
        var remaining = Int.max
        var truncated = false
        return buildNode(
            at: url,
            isDirectory: isDirectory,
            isExcluded: isExcluded,
            remaining: &remaining,
            truncated: &truncated,
            isLinked: isLinked,
            expanded: expanded
        )
    }

    /// Recursive build where each listed directory spends one unit of `remaining`. The root
    /// level is always listed; deeper levels stop descending once the budget is out, keeping
    /// `children: []` so the tree stays spliceable, and set `truncated` for the detached fill.
    /// `children: []` also marks unreadable folders, exactly as before.
    nonisolated private static func buildNode(
        at url: URL,
        isDirectory: Bool,
        isExcluded: Bool = false,
        remaining: inout Int,
        truncated: inout Bool,
        isRootLevel: Bool = false,
        isLinked: Bool = false,
        expanded: Set<String>
    ) -> IDEFileNode? {
        guard isDirectory else {
            return IDEFileNode(url: url, isDirectory: false)
        }
        if isLinked, !expanded.contains(url.path) {
            return IDEFileNode(url: url, isDirectory: true, children: [], isExcluded: isExcluded, isLinked: true)
        }
        if !isRootLevel {
            guard remaining > 0 else {
                truncated = true
                return IDEFileNode(url: url, isDirectory: true, children: [], isExcluded: isExcluded, isLinked: isLinked)
            }
            remaining -= 1
        }
        guard let entries = visibleEntries(of: url, includingExcluded: true, isLinked: isLinked) else {
            return IDEFileNode(url: url, isDirectory: true, children: [], isExcluded: isExcluded, isLinked: isLinked)
        }
        let children = entries.compactMap { entry in
            buildNode(
                at: entry.url,
                isDirectory: entry.isDirectory,
                isExcluded: entry.isExcluded,
                remaining: &remaining,
                truncated: &truncated,
                isLinked: entry.isLinked,
                expanded: expanded
            )
        }
        return IDEFileNode(url: url, isDirectory: true, children: children, isExcluded: isExcluded, isLinked: isLinked)
    }
}
