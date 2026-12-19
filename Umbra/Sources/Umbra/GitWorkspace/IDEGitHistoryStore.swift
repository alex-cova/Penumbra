import Foundation
import GitIntelligence
import Observation

/// One line of the workspace's history list: a commit with its place in the graph, or the
/// uncommitted-changes row on top of it.
struct IDEGitHistoryRow: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case commit, workingTree }

    let kind: Kind
    /// The commit's hash, or `GitGraphLayout.workingTreeHash`.
    let id: String
    /// Nil for the working-tree row.
    let commit: GitCommit?
    let graph: GitGraphRow
    /// How many files the working-tree row stands for.
    var changeCount = 0

    var isWorkingTree: Bool { kind == .workingTree }
}

/// The history list of the Git workspace: pages of `git log --all` laid out as a graph, the
/// uncommitted-changes row on top, and a filtered mode for searches.
///
/// **Paging** (`GitHistoryPaging`): the first request is 300 commits, each later one asks for three
/// times what is loaded, because an ordered log costs one full walk of history whatever its size. Only
/// the new commits are laid out (the layout carries on from the last page) and only on a background
/// task; a result that arrives after a reset (`generation`) is dropped.
///
/// **Working tree**: the row sits above HEAD and takes HEAD's lane, so it changes how later rows are
/// laid out; when it appears or goes away the loaded commits are laid out again (pure CPU, ~0.4 µs a
/// commit).
///
/// **Filtered mode** (a search, an author, a date or a path): one request of at most
/// `filteredLimit` commits, drawn as nodes without lines, since commits that are not neighbours must not
/// look connected.
@MainActor
@Observable
final class IDEGitHistoryStore {
    struct Filter: Equatable, Sendable {
        /// Nil is every ref (`--all`).
        var branch: String?
        var search = ""
        var author: String?
        var since: Date?
        var path: String?

        var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
        var isFiltered: Bool { !trimmedSearch.isEmpty || author != nil || since != nil || path != nil }
    }

    nonisolated static let filteredLimit = 500

    var filter = Filter() {
        didSet {
            guard oldValue != filter else { return }
            reload(debounced: oldValue.search != filter.search)
        }
    }

    /// Bumped each time `rows` is replaced or extended, so a view knows to reload without comparing arrays.
    private(set) var revision: UInt64 = 0
    private(set) var rows: [IDEGitHistoryRow] = []
    private(set) var isLoading = false
    /// No more commits to load.
    private(set) var isComplete = false
    private(set) var maximumLaneCount = 1
    private(set) var headHash: String?
    private(set) var failure: String?
    /// The filtered list was cut at `filteredLimit`.
    private(set) var isTruncated = false
    private(set) var workingTreeChanges = 0
    /// How many commits (not rows) are loaded.
    private(set) var loadedCommitCount = 0
    /// How many commits the list reaches in all, once git has counted them (`nil` until then and while filtered).
    private(set) var totalCommitCount: Int?

    @ObservationIgnored private var commits: [GitCommit] = []
    @ObservationIgnored private var layout = GitGraphLayout()
    @ObservationIgnored private var includesWorkingTree = false
    @ObservationIgnored private var indexByID: [String: Int] = [:]
    @ObservationIgnored private var generation: UInt64 = 0
    /// Bumped by `reload()` only (paging moves `generation` too), so a count survives the list growing.
    @ObservationIgnored private var resetCount: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Where the repository comes from; the controller sets it once it has a window.
    @ObservationIgnored var repository: @MainActor () async -> GitRepository?
    /// A commit to keep loaded across reloads (the selection): a reload that would drop it pages until it is back.
    @ObservationIgnored var keepLoaded: String?

    init(repository: @escaping @MainActor () async -> GitRepository?) {
        self.repository = repository
    }

    var isFiltered: Bool { filter.isFiltered }

    /// The row index of `hash`, when it is loaded.
    func index(of hash: String) -> Int? { indexByID[hash] }

    /// The nearest loaded commit above `hash` that has it as a parent (a child), if one is loaded.
    func child(of hash: String) -> String? {
        guard let start = indexByID[hash] else { return nil }
        var index = start - 1
        while index >= 0 {
            if rows[index].commit?.parents.contains(hash) == true { return rows[index].id }
            index -= 1
        }
        return nil
    }

    func row(at index: Int) -> IDEGitHistoryRow? { rows.indices.contains(index) ? rows[index] : nil }

    // MARK: - Loading

    /// Starts over with the first page. Everything in flight is dropped.
    func reload(debounced: Bool = false) {
        generation &+= 1
        resetCount &+= 1
        task?.cancel()
        isLoading = true
        failure = nil
        let generation = generation
        let filter = filter
        let provider = repository
        task = Task { [weak self] in
            if debounced { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            guard let repo = await provider() else {
                self?.finishWithoutRepository(generation: generation)
                return
            }
            let head = await repo.headCommit()
            do {
                if filter.isFiltered {
                    let found = try await Self.filteredCommits(in: repo, filter: filter)
                    self?.applyFiltered(found.commits, truncated: found.truncated, head: head, generation: generation)
                } else {
                    let page = try await repo.log(
                        scope: filter.branch.map { .branch($0) } ?? .all, limit: GitHistoryPaging.firstPageSize
                    )
                    await self?.applyFirstPage(page, head: head, generation: generation)
                }
            } catch {
                self?.fail(IDEGitSupport.describe(error), generation: generation)
            }
        }
    }

    /// Loads the next, larger page. Does nothing while loading, when history ended, or while filtered.
    func loadMore() {
        guard !isLoading, !isComplete, !isFiltered, !commits.isEmpty else { return }
        generation &+= 1
        let generation = generation
        let skip = commits.count
        let size = GitHistoryPaging.nextPageSize(loaded: skip)
        let scope: GitLogScope = filter.branch.map { .branch($0) } ?? .all
        let provider = repository
        isLoading = true
        task = Task { [weak self] in
            guard let repo = await provider() else {
                self?.finishWithoutRepository(generation: generation)
                return
            }
            do {
                let page = try await repo.log(scope: scope, skip: skip, limit: size)
                await self?.applyNextPage(page, requested: size, generation: generation)
            } catch {
                self?.fail(IDEGitSupport.describe(error), generation: generation)
            }
        }
    }

    /// Loads pages until `hash` is in the list or history ends; true when it is there. At most `maximumPages`
    /// requests, so a hash that is on no loaded branch cannot loop for long.
    @discardableResult
    func ensureLoaded(_ hash: String, maximumPages: Int = 12) async -> Bool {
        var requests = 0
        while indexByID[hash] == nil, !isComplete, !isFiltered, requests < maximumPages {
            if !isLoading { loadMore() }
            await task?.value
            requests += 1
            if failure != nil { break }
        }
        return indexByID[hash] != nil
    }

    /// The uncommitted-changes row appears with the first changed file and goes with the last.
    func setWorkingTreeChanges(_ count: Int) {
        guard count != workingTreeChanges else { return }
        let hadRow = includesWorkingTree
        workingTreeChanges = count
        guard !commits.isEmpty || hadRow, !isFiltered, !isLoading else {
            // A load in flight reads the count when it lands.
            return
        }
        if (count > 0) != hadRow {
            relayout()
        } else if let index = indexByID[GitGraphLayout.workingTreeHash] {
            rows[index].changeCount = count
            revision &+= 1
        }
    }

    // MARK: - Applying results

    private func finishWithoutRepository(generation: UInt64) {
        guard generation == self.generation else { return }
        rows = []
        commits = []
        indexByID = [:]
        isLoading = false
        isComplete = true
        failure = "This folder is not a Git repository."
        revision &+= 1
    }

    private func fail(_ message: String, generation: UInt64) {
        guard generation == self.generation else { return }
        isLoading = false
        failure = message
    }

    private func applyFirstPage(_ page: [GitCommit], head: String?, generation: UInt64) async {
        guard generation == self.generation, !Task.isCancelled else { return }
        let withWorkingTree = workingTreeChanges > 0
        let changes = workingTreeChanges
        let laid = await Self.layOut(page, head: head, workingTreeParent: withWorkingTree ? .some(head) : nil, changes: changes)
        guard generation == self.generation, !Task.isCancelled else { return }
        commits = page
        layout = laid.layout
        headHash = head
        isTruncated = false
        includesWorkingTree = withWorkingTree
        isComplete = GitHistoryPaging.isComplete(received: page.count, requested: GitHistoryPaging.firstPageSize)
        publish(laid.rows)
        isLoading = false
        settleWorkingTree()
        if !isFiltered { refreshTotal(reset: resetCount) }
        if let keep = keepLoaded, indexByID[keep] == nil, !isComplete, !isFiltered {
            Task { [weak self] in await self?.ensureLoaded(keep) }
        }
    }

    /// Counts the commits in the background; a list that was reset meanwhile ignores the answer.
    private func refreshTotal(reset: UInt64) {
        let scope: GitLogScope = filter.branch.map { .branch($0) } ?? .all
        let provider = repository
        Task { [weak self] in
            guard let repo = await provider(), let count = try? await repo.commitCount(scope: scope) else { return }
            guard let self, reset == self.resetCount else { return }
            self.totalCommitCount = count
        }
    }

    private func applyNextPage(_ page: [GitCommit], requested: Int, generation: UInt64) async {
        guard generation == self.generation, !Task.isCancelled else { return }
        var continuing = layout
        let rowsForPage = await Self.continueLayout(&continuing, page: page)
        guard generation == self.generation, !Task.isCancelled else { return }
        commits += page
        layout = continuing
        isComplete = GitHistoryPaging.isComplete(received: page.count, requested: requested)
        publish(rows + rowsForPage)
        isLoading = false
        settleWorkingTree()
    }

    private func applyFiltered(_ found: [GitCommit], truncated: Bool, head: String?, generation: UInt64) {
        guard generation == self.generation, !Task.isCancelled else { return }
        totalCommitCount = nil
        commits = found
        headHash = head
        includesWorkingTree = false
        isTruncated = truncated
        isComplete = true
        let isolated = found.map { commit in
            IDEGitHistoryRow(
                kind: .commit, id: commit.hash, commit: commit,
                graph: .isolated(isMerge: commit.isMerge, isHead: commit.hash == head)
            )
        }
        publish(isolated)
        isLoading = false
    }

    /// A change count that moved while a page was loading may have flipped the row.
    private func settleWorkingTree() {
        if (workingTreeChanges > 0) != includesWorkingTree { relayout() }
    }

    /// Lays out the loaded commits again, with or without the working-tree row.
    private func relayout() {
        let generation = generation
        let loaded = commits
        let head = headHash
        let changes = workingTreeChanges
        let withWorkingTree = changes > 0
        Task { [weak self] in
            let laid = await Self.layOut(loaded, head: head, workingTreeParent: withWorkingTree ? .some(head) : nil, changes: changes)
            guard let self, generation == self.generation else { return }
            self.layout = laid.layout
            self.includesWorkingTree = withWorkingTree
            self.publish(laid.rows)
            self.settleWorkingTree()
        }
    }

    private func publish(_ newRows: [IDEGitHistoryRow]) {
        rows = newRows
        loadedCommitCount = commits.count
        var index: [String: Int] = [:]
        index.reserveCapacity(newRows.count)
        var lanes = 1
        for (position, row) in newRows.enumerated() {
            index[row.id] = position
            lanes = max(lanes, row.graph.laneCount)
        }
        indexByID = index
        maximumLaneCount = lanes
        revision &+= 1
    }

    // MARK: - Background work

    private struct Laid: Sendable {
        var layout: GitGraphLayout
        var rows: [IDEGitHistoryRow]
    }

    nonisolated private static func rows(from commits: [GitCommit], graphs: [GitGraphRow]) -> [IDEGitHistoryRow] {
        zip(commits, graphs).map { IDEGitHistoryRow(kind: .commit, id: $0.hash, commit: $0, graph: $1) }
    }

    /// `workingTreeParent` is `nil` for no working-tree row, and `.some(head)` (itself possibly nil, on an
    /// unborn branch) for one over `head`.
    nonisolated private static func layOut(
        _ commits: [GitCommit], head: String?, workingTreeParent: String??, changes: Int
    ) async -> Laid {
        await Task.detached(priority: .userInitiated) {
            var layout = GitGraphLayout(headHash: head)
            var rows: [IDEGitHistoryRow] = []
            rows.reserveCapacity(commits.count + 1)
            if let parent = workingTreeParent {
                let graph = layout.appendWorkingTree(parent: parent)
                rows.append(IDEGitHistoryRow(
                    kind: .workingTree, id: GitGraphLayout.workingTreeHash, commit: nil, graph: graph, changeCount: changes
                ))
            }
            rows += Self.rows(from: commits, graphs: layout.append(commits))
            return Laid(layout: layout, rows: rows)
        }.value
    }

    nonisolated private static func continueLayout(_ layout: inout GitGraphLayout, page: [GitCommit]) async -> [IDEGitHistoryRow] {
        let start = layout
        let result = await Task.detached(priority: .userInitiated) { () -> (GitGraphLayout, [IDEGitHistoryRow]) in
            var copy = start
            let graphs = copy.append(page)
            return (copy, Self.rows(from: page, graphs: graphs))
        }.value
        layout = result.0
        return result.1
    }

    /// A search result: commits whose message, author or hash match, merged newest first.
    nonisolated private static func filteredCommits(
        in repo: GitRepository, filter: Filter
    ) async throws -> (commits: [GitCommit], truncated: Bool) {
        let scope: GitLogScope = filter.branch.map { .branch($0) } ?? .all
        let paths = filter.path.map { [$0] } ?? []
        let limit = filteredLimit + 1
        let text = filter.trimmedSearch
        var found: [String: GitCommit] = [:]
        func add(_ commits: [GitCommit]) { for commit in commits { found[commit.hash] = commit } }

        if text.isEmpty {
            add(try await repo.log(scope: scope, author: filter.author, paths: paths, since: filter.since, limit: limit))
        } else {
            add(try await repo.log(scope: scope, grep: text, author: filter.author, paths: paths, since: filter.since, limit: limit))
            if filter.author == nil {
                add(try await repo.log(scope: scope, author: text, paths: paths, since: filter.since, limit: limit))
            }
            if (4...40).contains(text.count), text.allSatisfy(\.isHexDigit),
               let byHash = try? await repo.commit(hash: text)?.commit,
               filter.author == nil || byHash.author == filter.author {
                add([byHash])
            }
        }
        let ordered = found.values.sorted { $0.date == $1.date ? $0.hash < $1.hash : $0.date > $1.date }
        return (Array(ordered.prefix(filteredLimit)), ordered.count > filteredLimit)
    }
}
