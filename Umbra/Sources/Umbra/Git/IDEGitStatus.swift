import AppKit
import Foundation
import GitIntelligence
import JavaIntelligence
import Observation

enum IDEGitFileStatus: Equatable {
    case modified
    case added
    case untracked
    case conflicted
    case ignored
}

struct IDEGitChange: Identifiable, Equatable, Sendable {
    let path: String
    let relativePath: String
    var staged: IDEGitFileStatus?
    var unstaged: IDEGitFileStatus?
    /// The old path of a rename or copy. Nil for every other change.
    var originalPath: String? = nil
    /// Porcelain index code. The explorer tint in `staged` collapses `D`, `R`, and `C`.
    var indexCode: Character = " "
    /// Porcelain work-tree code. The row's letter is read from this, not from `unstaged`.
    var worktreeCode: Character = " "

    var id: String { path }
}

struct IDEGitCommit: Identifiable, Equatable, Sendable {
    var graph: GitGraphRow?
    let hash: String
    let shortHash: String
    let author: String
    let relativeDate: String
    let refs: String
    let parents: [String]
    let subject: String

    var id: String { hash }
}

extension IDEGitCommit {
    nonisolated(unsafe) private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    /// A log row for `commit`: what the Log's actions take.
    init(_ commit: GitCommit, graph: GitGraphRow? = nil) {
        self.init(
            graph: graph,
            hash: commit.hash,
            shortHash: commit.shortHash,
            author: commit.author,
            relativeDate: Self.relativeFormatter.localizedString(for: commit.date, relativeTo: Date()),
            refs: commit.refs.map(\.name).filter { $0 != "HEAD" }.joined(separator: ", "),
            parents: commit.parents,
            subject: commit.subject
        )
    }
}

/// Resumes a trust question's continuation once, whichever of confirm, cancel or close comes first.
@MainActor
private final class TrustAnswer {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func resolve(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// Hands the paths a background revert changed back to the main actor.
private nonisolated final class RevertOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []

    var value: Set<String> { lock.withLock { paths } }
    func set(_ newValue: Set<String>) { lock.withLock { paths = newValue } }
}

/// `git status` for the open project, exposed to the Explorer as per-path statuses. Refreshed on
/// demand (saves, app activation) and by `IDEProjectWatcher` batches so commits/stages from the
/// terminal show up too. Silently empty when the folder is not a git repository or git is unavailable.
@MainActor
@Observable
final class IDEGitStatusModel {
    private(set) var statuses: [String: IDEGitFileStatus] = [:]
    private(set) var dirtyDirectories: Set<String> = []
    private(set) var currentBranch: String?
    private(set) var changes: [IDEGitChange] = []
    /// Absolute path to that path's change. Rebuilt only when `changes` changes, so an explorer
    /// row can speak Deleted or Renamed with a dictionary lookup.
    private(set) var changeByPath: [String: IDEGitChange] = [:]
    /// Absolute paths in conflict, from the same snapshot as `changes`. The editor banner reads
    /// this set. It does not call `status(for:)` and it does not scan the buffer.
    private(set) var conflictedPaths: Set<String> = []
    private(set) var commits: [IDEGitCommit] = []
    private(set) var commitDetailText: String?
    /// The files the selected commit changed (all of them, also in a file's history).
    private(set) var selectedCommitFiles: [GitChangedFile] = []
    /// The path (`GitChangedFile.path`) of the file shown in the History pane's diff editor; nil
    /// shows the commit's whole patch. Cleared when another commit is selected.
    var selectedCommitFile: String?
    private(set) var branches: [String] = []
    private(set) var localBranches: [String] = []
    /// The current branch against its upstream; nil without one (a branch never pushed).
    private(set) var sync: GitSyncStatus?
    /// HEAD and the merge, rebase, cherry-pick or revert in progress, read from `.git` on every refresh.
    private(set) var repositoryState = GitRepositoryState(head: .unknown)
    private(set) var authors: [String] = []
    var historyBranch: String?
    var historyAuthor: String?
    /// Only commits newer than this (the Log's date menu); nil lists every date.
    var historySince: Date?
    /// Only commits touching this folder or file (relative to the root); empty for all.
    var historyPathFilter = ""
    /// A commit to select as soon as the next history load lands (set by ``revealCommit(_:inHistoryOf:)``).
    @ObservationIgnored var pendingRevealHash: String?
    /// How many commits the log asks for; "Load more" raises it.
    private(set) var historyLimit = 300
    /// True after a history load for the current list has applied. False until then, and again
    /// when the list is cleared, so an empty log says "Loading history…" instead of "No commits".
    private(set) var historyDidLoad = false
    /// Every selected commit in the Log (⌘/⇧-click); `selectedCommitHash` is the primary one.
    var selectedCommitHashes: Set<String> = []
    /// Where ⇧-click and ⇧-arrow ranges start. Unlike `selectedCommitHash` (the commit whose detail
    /// shows) it stays put while a range grows or shrinks.
    var commitSelectionAnchor: String?
    /// The branches that contain the selected commit.
    private(set) var commitBranches: [String] = []
    /// The history of selected lines of a file, shown in place of the log while it is set.
    var lineHistory: IDEGitLineHistory?
    /// The file whose history the History tab is showing (an absolute path), or nil for the whole repository.
    private(set) var historyFilePath: String?
    var historySearch = ""
    private(set) var isBusy = false
    /// The progress line of the fetch, pull or push that is running (nil when none is, or git has
    /// said nothing yet). The status bar and the Changes header show it.
    private(set) var networkProgress: GitProgress?
    /// True while a fetch, update, push or tag push runs. These take no part in the local
    /// mutation lane (a slow or stalled remote must not hold Stage and Commit), so one running does
    /// not delay a stage or a commit; git's own `index.lock` settles the rare overlap with an
    /// update that rewrites the working tree. `cancelNetworkActions()` stops them.
    private(set) var isNetworkBusy = false
    /// Every local and remote-tracking branch with its upstream and ahead/behind, from the last refresh.
    private(set) var branchInfos: [GitBranch] = []
    private(set) var tags: [GitTag] = []
    private(set) var remoteInfos: [GitRemote] = []
    /// The result of the last Compare with Branch; nil until one runs.
    private(set) var comparison: GitComparison?
    /// Set once the repository's `commit.template` was offered, so it is not put back after a commit.
    @ObservationIgnored var templateOffered = false
    /// The stash, newest first, reloaded when refs change.
    var stashes: [GitStash] = []
    /// The stash the Stashes tab has selected (by commit, since indices shift), and its files.
    var selectedStashHash: String?
    /// The file of the selected stash the Stashes list and the inspector show.
    var selectedStashFileID: String?
    var stashFiles: [GitStashChange] = []
    /// Sheets the git features present, one at a time, in the window's root view.
    let sheets = IDEGitSheetQueue()
    private(set) var actionStatus = ""
    /// Called with each git action's outcome line (`true` when it failed), so the host can post a
    /// notification.
    @ObservationIgnored var onActionReport: (@MainActor (_ message: String, _ isFailure: Bool) -> Void)?
    /// False when `actionStatus` is a successful git report rather than a failure.
    private(set) var actionFailed = false
    var commitMessage = "" {
        didSet { if commitMessage != oldValue { scheduleDraftSave() } }
    }
    /// Where the message typed and not committed is kept, per repository (`IDEGitCommitDrafts`).
    @ObservationIgnored var commitDrafts = IDEGitCommitDrafts()
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var isRestoringDraft = false
    /// Amend, sign-off and skip-hooks, kept between commits in this window.
    var commitOptions = IDEGitCommitOptions()
    /// Inspects the given staged Java and Swift files for the commit check ("Analyze Code"); set by the window,
    /// which owns the Java index and the inspection profile.
    @ObservationIgnored var codeAnalysisProvider: (@MainActor (_ files: [URL]) async -> IDEGitCommitFacts.CodeAnalysis?)?
    /// The Changes selection. One owner: the repository root, the section (the side), and the path.
    private var changeSelection = IDEGitChangeSelection()
    /// The row that drives the diff. It is always a member of `selectedChanges` when set.
    var selectedChange: IDEGitListedChange? { changeSelection.primary }
    /// Every selected row. A path in two sections is two rows.
    var selectedChanges: Set<IDEGitListedChange> { changeSelection.rows }
    /// The primary row's path. Actions that take files use `selectedChangePaths`.
    var selectedChangePath: String? { changeSelection.primary?.path }
    /// The paths of the selected rows, one entry when both sections of a file are selected.
    var selectedChangePaths: Set<String> { changeSelection.paths }
    var selectedCommitHash: String?
    var isRepository: Bool { repositoryRoot != nil }
    var repositoryRootPath: String? { repositoryRoot }
    /// The latest status attempt. A failure keeps the previous snapshot. Cancellation does not change this.
    private(set) var refreshState: GitRefreshState = .unavailable
    /// `IDEGitChrome.isVisible(refreshState)`, observed on its own. The state changes on every refresh (a watcher
    /// batch starts one, and a Gradle sync writes files for a minute), but chrome that only asks whether a
    /// repository is there (the sidebar and bottom tabs, menus) must not re-evaluate for each of them.
    private(set) var isChromeVisible = false

    /// The latest pass for this root found no repository. Cleared when the root changes or a repository is loaded.
    private var isKnownNotRepository = false

    private func setRefreshState(_ state: GitRefreshState) {
        refreshState = state
        let visible = IDEGitChrome.isVisible(state)
        if visible != isChromeVisible { isChromeVisible = visible }
    }
    /// Git's message when the latest status failed. Nil after a success, and nil when the folder is not a repository.
    var refreshError: String? { refreshState.failureMessage }
    /// The snapshot from the last successful status. Nil until one succeeds, and nil when the folder is not a repository.
    private(set) var workspaceSnapshot: GitWorkspaceSnapshot?
    /// Bumped when a refresh is requested, a mutation starts, or the root changes.
    /// A load applies only when this is still the value it captured.
    private(set) var refreshEpoch: UInt64 = 0
    /// Bumped only when a mutation starts or the root changes: the events after which a load that
    /// began earlier shows a state that is no longer true. A plain `refresh()` does not move it, so
    /// a status that finishes while more refreshes were requested still publishes (and the queued
    /// pass then runs), instead of being dropped by every request that arrived meanwhile.
    private(set) var mutationEpoch: UInt64 = 0
    @ObservationIgnored private(set) var rootGeneration: UInt64 = 0
    /// The epoch of the snapshot now showing. Older loads record ``lastDroppedRefreshEpoch`` instead.
    private(set) var lastAppliedRefreshEpoch: UInt64 = 0
    private(set) var lastDroppedRefreshEpoch: UInt64?
    /// True when the last successful refresh saw `HEAD` move. The gutter cache uses this.
    private(set) var headMoved = false
    /// Relative paths whose diff should reload after the last successful refresh.
    private(set) var refreshedRelativePaths: Set<String> = []

    /// True when an open editor inside the repository still has unsaved edits. Switch, pull and the
    /// other operations that read or rewrite the working tree save them first (`saveUnsavedEditors`).
    @ObservationIgnored var hasUnsavedEditors: (@MainActor () -> Bool)?
    /// Saves those editors and returns the names of the files that could not be written. Without
    /// it, an operation that needs saved files refuses instead.
    @ObservationIgnored var saveUnsavedEditors: (@MainActor () async -> [String])?
    /// Reloads clean editor buffers after a switch or pull has changed files on disk.
    @ObservationIgnored var onWorkingTreeChanged: (@MainActor () -> Void)?
    /// Called after every status refresh has been applied (saves, app activation, watcher batches).
    @ObservationIgnored var onRefreshed: (@MainActor () -> Void)?
    /// Called when `compare(with:)` has a result, so the host can show the Compare tab.
    @ObservationIgnored var onShowComparison: (@MainActor () -> Void)?
    /// Asks the History panel to select its Stashes sub-tab.
    @ObservationIgnored var requestShowStashes: (@MainActor () -> Void)?

    private var repositoryRoot: String?

    @ObservationIgnored private(set) var rootURL: URL?
    @ObservationIgnored private(set) var repository: GitRepository?
    /// Runner used for discovery. Tests replace it before `setRoot`. The repository keeps the runner it was discovered with.
    @ObservationIgnored var gitRunner: any GitRunning
    /// The workspace watches this directory. Nil when the project is not a repository.
    @ObservationIgnored var onGitDirectory: ((URL?) -> Void)?
    @ObservationIgnored private var lastGitDirectoryPath: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshToken: UUID?
    @ObservationIgnored private var needsAnotherPass = false
    /// The commit HEAD named at the last applied snapshot; a different one means HEAD moved even
    /// when the branch kept its name.
    @ObservationIgnored private var lastHeadCommit: String?
    @ObservationIgnored private var ignoredTask: Task<Void, Never>?
    /// Absolute paths the last `--ignored` pass reported. A refresh's snapshot (run without
    /// `--ignored`) keeps them until the next pass replaces them, so ignored rows in the Explorer
    /// do not flash undimmed on every refresh.
    @ObservationIgnored private var ignoredPaths: Set<String> = []
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var pendingInvalidations: Set<String> = []
    @ObservationIgnored private var mutationTasks: [UUID: Task<Void, Never>] = [:]
    /// The running network actions, so Cancel can stop them and nothing else.
    @ObservationIgnored private var networkTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var networkBusyCount = 0
    /// Patches, changed files and containing branches of commits already read; shared with the Git workspace.
    @ObservationIgnored let commitDetails = IDEGitCommitDetailsLoader()
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var commitDetailTask: Task<Void, Never>?
    @ObservationIgnored var autoFetchTask: Task<Void, Never>?
    @ObservationIgnored private var busyCount = 0
    /// Which repositories may run their own hooks and config-named programs when Umbra changes
    /// them. Tests replace it; the app shares one store across windows.
    @ObservationIgnored let gitTrust: ProjectTrustStore
    /// The trust question being asked, so two actions started together share one sheet.
    @ObservationIgnored private var trustPrompt: Task<Bool, Never>?
    /// Names this window's credential prompts to the askpass server.
    @ObservationIgnored let askPassSession = UUID().uuidString
    /// Refs changed (or may have) since the log was loaded. A status refresh alone does not reload
    /// the log: a save or a stage cannot change it, and the log costs a `log --all` per reload.
    @ObservationIgnored private var historyStale = true
    /// New commits may have new authors; typing in the search box must not re-read them.
    @ObservationIgnored private var authorsStale = true

    init(runner: any GitRunning = IDEGitSupport.runner, trust: ProjectTrustStore = IDESharedServices.shared.gitTrust) {
        gitTrust = trust
        gitRunner = IDEGitTrustRunner(base: runner, trust: trust)
        // Lives as long as the workspace (the app), so the observer is never removed.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noteRefsChanged()
                self?.refresh()
            }
        }
    }

    func setRoot(_ url: URL?) {
        rootGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshToken = nil
        ignoredTask?.cancel()
        ignoredTask = nil
        ignoredPaths = []
        syncTask?.cancel()
        syncTask = nil
        // A local action that is running (a commit with its hooks, a rebase) is not cancelled: git
        // would be killed halfway, and its result is simply no longer shown. Network actions are.
        for task in networkTasks.values { task.cancel() }
        networkTasks.removeAll()
        mutationTasks.removeAll()
        networkBusyCount = 0
        historyTask?.cancel()
        historyTask = nil
        commitDetailTask?.cancel()
        commitDetailTask = nil
        autoFetchTask?.cancel()
        autoFetchTask = nil
        isNetworkBusy = false
        networkProgress = nil
        sheets.cancelAll()
        registerAskPass(active: url != nil)
        repository = nil
        isKnownNotRepository = false
        refreshEpoch &+= 1
        mutationEpoch &+= 1
        lastHeadCommit = nil
        setRefreshState(.unavailable)
        workspaceSnapshot = nil
        headMoved = false
        refreshedRelativePaths = []
        pendingInvalidations = []
        publishGitDirectory(nil)
        commits = []
        historyDidLoad = false
        commitGraphCheckedRoot = nil
        lastCommitGraphOutcome = nil
        selectedCommitHash = nil
        commitSelectionAnchor = nil
        selectedCommitFile = nil
        commitDetailText = nil
        selectedCommitFiles = []
        historyFilePath = nil
        needsAnotherPass = false
        historyStale = true
        authorsStale = true
        flushDraft()
        rootURL = url?.standardizedFileURL
        isRestoringDraft = true
        commitMessage = rootURL.flatMap { commitDrafts.draft(for: $0.path) } ?? ""
        isRestoringDraft = false
        changeSelection = IDEGitChangeSelection()
        actionStatus = ""
        actionFailed = false
        apply(GitSnapshot())
        guard rootURL != nil else { return }
        refresh()
        startAutoFetch()
    }

    /// `invalidating` lists absolute paths a watcher saw change. Their diffs reload even when the
    /// status letters stayed the same (a second edit of a file that was already modified).
    func refresh(invalidating paths: Set<String> = []) {
        guard let rootURL else { return }
        pendingInvalidations.formUnion(paths)
        refreshEpoch &+= 1
        let epoch = refreshEpoch
        if refreshTask != nil {
            needsAnotherPass = true
            return
        }
        beginRefresh(epoch: epoch, rootURL: rootURL)
    }

    /// A mutation has started. An in-flight status from before it must not apply.
    func invalidateForMutation() {
        refreshEpoch &+= 1
        mutationEpoch &+= 1
        if refreshTask != nil { needsAnotherPass = true }
        if let snapshot = workspaceSnapshot {
            setRefreshState(.stale(last: snapshot))
        }
    }

    private func beginRefresh(epoch: UInt64, rootURL: URL) {
        let previousState = refreshState
        if let snapshot = workspaceSnapshot {
            setRefreshState(.stale(last: snapshot))
        } else if !isKnownNotRepository {
            setRefreshState(.loading(last: nil))
        }
        // else: the last pass found no repository here. Announcing `.loading` would show the Changes tab for
        // the length of every refresh and hide it again, on each batch of file changes.
        let existing = repository
        let runner = gitRunner
        ignoredTask?.cancel()
        let token = UUID()
        refreshToken = token
        let mutationAtStart = mutationEpoch
        refreshTask = Task { [weak self] in
            let loaded = await Self.loadSnapshot(root: rootURL, existing: existing, runner: runner)
            guard let self else { return }
            guard self.refreshToken == token else { return }
            let superseded = self.mutationEpoch != mutationAtStart
            let cancelled = Task.isCancelled || self.rootURL != rootURL
            if cancelled {
                if self.mutationEpoch == mutationAtStart { self.setRefreshState(previousState) }
                self.endRefresh(token: token)
                return
            }
            if superseded {
                self.lastDroppedRefreshEpoch = epoch
                self.endRefresh(token: token)
                return
            }
            switch loaded {
            case .cancelled:
                self.setRefreshState(previousState)
                self.endRefresh(token: token)
            case .unavailable:
                self.applyUnavailable(token: token)
            case .failed(let message):
                self.setRefreshState(.failed(last: self.workspaceSnapshot, message: message))
                self.endRefresh(token: token)
            case .loaded(let repo, let snapshot, let entries, let state, let infos):
                self.applyLoaded(
                    repo: repo, snapshot: snapshot, entries: entries, state: state, infos: infos, epoch: epoch,
                    token: token
                )
            }
        }
    }

    private func endRefresh(token: UUID) {
        guard refreshToken == token else { return }
        refreshTask = nil
        refreshToken = nil
        kickQueuedRefresh()
    }

    private func kickQueuedRefresh() {
        guard needsAnotherPass, let rootURL else { return }
        needsAnotherPass = false
        beginRefresh(epoch: refreshEpoch, rootURL: rootURL)
    }

    private func applyUnavailable(token: UUID) {
        isKnownNotRepository = true
        repository = nil
        workspaceSnapshot = nil
        ignoredPaths = []
        headMoved = repositoryRoot != nil
        lastHeadCommit = nil
        refreshedRelativePaths = []
        pendingInvalidations = []
        apply(GitSnapshot())
        changeSelection = IDEGitChangeSelection()
        setRefreshState(.unavailable)
        publishGitDirectory(nil)
        onRefreshed?()
        endRefresh(token: token)
    }

    private func applyLoaded(
        repo: GitRepository, snapshot: GitSnapshot, entries: [GitStatusEntry], state: GitRepositoryState,
        infos: [GitBranch], epoch: UInt64, token: UUID
    ) {
        isKnownNotRepository = false
        let oldPaths = Set(changes.map(\.relativePath))
        // Captured before `apply` replaces `changes`. An unstaged rename's tab is keyed by the
        // old path, which is gone from the next snapshot once the rename is committed or reverted.
        let previousOriginalPaths = changes.compactMap(\.originalPath)
        let headChanged = state.head != repositoryState.head || snapshot.headCommit != lastHeadCommit
        lastHeadCommit = snapshot.headCommit
        repository = repo
        publishGitDirectory(repo.gitDirectory)
        var published = snapshot
        published.sync = syncKeepingLists(from: infos, previous: sync)
        for path in ignoredPaths where published.statuses[path] == nil {
            published.statuses[path] = .ignored
        }
        apply(published)
        headMoved = headChanged
        var affected = Set(published.changes.map(\.relativePath)).symmetricDifference(oldPaths)
        // A rename's diff reads the old path as well as the new one.
        for path in previousOriginalPaths where !path.isEmpty { affected.insert(path) }
        for path in published.changes.compactMap(\.originalPath) where !path.isEmpty { affected.insert(path) }
        affected.formUnion(relativeInvalidations(repositoryRoot: repo.root.standardizedFileURL.path))
        if let selected = selectedChangePath, let relative = relativePath(for: selected) {
            affected.insert(relative)
        }
        refreshedRelativePaths = affected
        pendingInvalidations = []
        let workspace = GitWorkspaceSnapshot(
            id: repo.id, generation: epoch, state: state, branchName: published.currentBranch,
            entries: entries, upstream: Self.upstream(from: infos), fetchedAt: Date()
        )
        workspaceSnapshot = workspace
        setRefreshState(.idle(workspace))
        lastAppliedRefreshEpoch = epoch
        changeSelection = changeSelection.reconciled(
            with: IDEGitChangeRows.listed(in: changes),
            repositoryRoot: published.repositoryRoot
        )
        offerCommitTemplate()
        if historyStale {
            historyStale = false
            loadHistory()
            loadStashes()
        }
        startIgnoredPass(repo: repo, mutation: mutationEpoch)
        fillSyncCommitsIfNeeded()
        onRefreshed?()
        endRefresh(token: token)
    }

    private func publishGitDirectory(_ url: URL?) {
        let path = url?.standardizedFileURL.path
        guard path != lastGitDirectoryPath else { return }
        lastGitDirectoryPath = path
        onGitDirectory?(url)
    }

    private func relativeInvalidations(repositoryRoot: String) -> Set<String> {
        var relative: Set<String> = []
        for path in pendingInvalidations {
            if let rel = IDEGitSupport.relativePath(for: path, repositoryRoot: repositoryRoot), rel != "." {
                relative.insert(rel)
            }
        }
        return relative
    }

    private static func upstream(from infos: [GitBranch]) -> GitUpstream? {
        guard let current = infos.first(where: \.isCurrent), let name = current.upstream else { return nil }
        return GitUpstream(name: name, ahead: current.ahead, behind: current.behind, gone: current.upstreamIsGone)
    }

    /// Counts come from `branchList`, which already prints ahead/behind. Commit lists stay until those counts change.
    private func syncKeepingLists(from infos: [GitBranch], previous: GitSyncStatus?) -> GitSyncStatus? {
        guard let upstream = Self.upstream(from: infos), !upstream.gone else { return nil }
        let keep = previous?.upstream == upstream.name && previous?.ahead == upstream.ahead && previous?.behind == upstream.behind
        return GitSyncStatus(
            upstream: upstream.name, ahead: upstream.ahead, behind: upstream.behind,
            outgoing: keep ? (previous?.outgoing ?? []) : [],
            incoming: keep ? (previous?.incoming ?? []) : []
        )
    }

    private func fillSyncCommitsIfNeeded() {
        guard let sync, (sync.ahead > 0 || sync.behind > 0), sync.outgoing.isEmpty, sync.incoming.isEmpty else { return }
        guard let rootURL, let repository else { return }
        let mutation = mutationEpoch
        let ahead = sync.ahead
        let behind = sync.behind
        let upstream = sync.upstream
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            let lists = await repository.upstreamCommitLists()
            guard let self, !Task.isCancelled, self.mutationEpoch == mutation, self.rootURL == rootURL else { return }
            guard var current = self.sync, current.upstream == upstream, current.ahead == ahead, current.behind == behind else { return }
            current = GitSyncStatus(
                upstream: current.upstream, ahead: current.ahead, behind: current.behind,
                outgoing: lists.outgoing, incoming: lists.incoming
            )
            self.sync = current
        }
    }

    private func startIgnoredPass(repo: GitRepository, mutation: UInt64) {
        ignoredTask?.cancel()
        let root = rootURL
        ignoredTask = Task { [weak self] in
            let entries: [String]
            do {
                entries = try await repo.ignoredPaths()
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.mutationEpoch == mutation, self.rootURL == root else { return }
            self.mergeIgnored(entries, toplevel: repo.root.standardizedFileURL.path)
        }
    }

    /// Replaces the ignored paths without touching the staged and unstaged rows from the hot
    /// snapshot: paths no longer ignored are dropped, new ones added.
    private func mergeIgnored(_ entries: [String], toplevel: String) {
        var fresh: Set<String> = []
        for path in entries {
            var relative = path
            if relative.hasSuffix("/") { relative.removeLast() }
            fresh.insert((toplevel as NSString).appendingPathComponent(relative))
        }
        var next = statuses
        for path in ignoredPaths.subtracting(fresh) where next[path] == .ignored {
            next[path] = nil
        }
        for path in fresh where next[path] == nil {
            next[path] = .ignored
        }
        ignoredPaths = fresh
        if next != statuses { statuses = next }
    }

    /// A branch, tag, HEAD or remote ref moved (the project watcher saw `.git/refs`, `packed-refs`,
    /// `HEAD`…): the next refresh reloads the log and the author list.
    func setHistoryLimit(_ value: Int) { historyLimit = value }
    func setTags(_ value: [GitTag]) { tags = value }
    func setRemotes(_ value: [GitRemote]) { remoteInfos = value }
    func setComparison(_ value: GitComparison?) { comparison = value }

    /// Bumped whenever refs may have moved (the same moments `noteRefsChanged()` marks the log stale), so
    /// a view that shows history reloads on a ref change and never on a save or a stage.
    private(set) var refsGeneration: UInt64 = 0

    /// What Umbra moved in this repository, newest first (the Undo History destination), with whether
    /// each could be undone right now.
    var operationJournal: [GitOperationRecord] = []
    var undoAssessments: [UUID: GitUndoAssessment] = [:]
    var reflogEntries: [GitReflogEntry] = []
    var submodules: [GitSubmodule] = []
    /// The repository the commit-graph check already ran for, and what it did (tests read it).
    @ObservationIgnored var commitGraphCheckedRoot: String?
    @ObservationIgnored var lastCommitGraphOutcome: GitCommitGraphOutcome?
    /// Told after a worktree was added, removed, locked or pruned, so the workspace re-reads the list.
    @ObservationIgnored var onWorktreesChanged: (@MainActor () -> Void)?
    @ObservationIgnored var hasPrunedRecovery = false

    func noteRefsChanged() {
        historyStale = true
        authorsStale = true
        refsGeneration &+= 1
        commitDetails.invalidateBranches()
    }

    /// Narrows the History tab to the commits that touched `path` (following renames).
    func showFileHistory(path: String) {
        guard relativePath(for: path) != nil else { return }
        historyFilePath = path
        selectCommit(nil)
        commits = []
        historyDidLoad = false
        loadHistory()
    }

    /// `git blame` of the file at `path` (absolute) against `contents`, the editor's live text, so
    /// unsaved edits come back as uncommitted lines. Nil when the file is outside the repository or
    /// git has no blame for it (untracked, or a repository without commits).
    func blame(path: String, contents: Data, options: GitBlameOptions = .default) async -> [GitBlameLine]? {
        guard let rootURL, let relative = relativePath(for: path) else { return nil }
        return await Self.loadBlame(root: rootURL, existing: repository, relativePath: relative, contents: contents, options: options)
    }

    /// Blame of `relativePath` as it was in `revision` (Annotate Revision): nothing of the working
    /// tree is read. Nil when the repository is not this window's, or git has no blame for it.
    func blame(revision: String, relativePath: String, repositoryRoot: String, options: GitBlameOptions = .default) async -> [GitBlameLine]? {
        guard let rootURL, repositoryRootPath == repositoryRoot else { return nil }
        return await Self.loadBlame(root: rootURL, existing: repository, relativePath: relativePath, revision: revision, options: options)
    }

    /// The commit's full message body (empty when it has none), for the blame popover.
    func commitMessageBody(hash: String) async -> String? {
        guard let rootURL, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: repository),
              let message = try? await repo.commit(hash: hash)?.body else { return nil }
        // `body` is the whole message; the popover shows the subject itself.
        guard let newline = message.firstIndex(of: "\n") else { return "" }
        return String(message[newline...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `relativePath` as `revision` stored it; nil when that version has no such file.
    func fileContents(at revision: GitRevision, relativePath: String) async -> Data? {
        guard let rootURL, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: repository) else { return nil }
        return try? await repo.fileContents(at: revision, path: relativePath)
    }

    /// Shows `hash` in the History tab of `path`: the log narrowed to that file's history with the
    /// commit selected once it has loaded (an old commit may sit beyond the loaded rows, so the
    /// selection waits for the list rather than guessing).
    func revealCommit(_ hash: String, inHistoryOf path: String) {
        pendingRevealHash = hash
        showFileHistory(path: path)
    }

    /// The blob of `relativePath` in `HEAD`. `found` is false when git could not be asked;
    /// `data` is nil when `HEAD` has no such file.
    func headContents(relativePath: String) async -> (found: Bool, data: Data?) {
        guard let rootURL else { return (false, nil) }
        return await Self.loadHead(root: rootURL, existing: repository, relativePath: relativePath)
    }

    /// Back to the history of the whole repository.
    func clearFileHistory() {
        guard historyFilePath != nil else { return }
        historyFilePath = nil
        selectCommit(nil)
        commits = []
        historyDidLoad = false
        loadHistory()
    }

    func loadHistory(debounced: Bool = false) {
        guard let rootURL else { return }
        historyTask?.cancel()
        if commits.isEmpty { historyDidLoad = false }
        let branch = historyBranch
        let author = historyAuthor
        let search = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filePath = historyFilePath.flatMap { relativePath(for: $0) }
        let existing = repository
        let includeAuthors = authorsStale || authors.isEmpty
        let since = historySince
        let limit = historyLimit
        let folder = historyPathFilter.trimmingCharacters(in: .whitespaces)
        let paths = folder.isEmpty ? [] : [folder]
        historyTask = Task { [weak self] in
            if debounced { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            let loaded = await Self.loadHistory(
                root: rootURL, existing: existing, branch: branch, author: author, search: search,
                filePath: filePath, includeAuthors: includeAuthors, since: since, paths: paths, limit: limit
            )
            guard let self, !Task.isCancelled, self.rootURL == rootURL else { return }
            // The file changed (or was cleared) while this loaded: its commits are for another list.
            guard self.historyFilePath.flatMap({ self.relativePath(for: $0) }) == filePath else { return }
            if loaded.repository != nil { self.repository = loaded.repository }
            let commits = Self.present(loaded.history)
            if loaded.history.branches != self.branches { self.branches = loaded.history.branches }
            if includeAuthors {
                self.authorsStale = false
                if loaded.history.authors != self.authors { self.authors = loaded.history.authors }
            }
            if commits != self.commits { self.commits = commits }
            self.historyDidLoad = true
            self.scheduleCommitGraphIfNeeded()
            if let selected = self.selectedCommitHash, !commits.contains(where: { $0.hash == selected }) {
                self.selectCommit(nil)
            }
            if let reveal = self.pendingRevealHash {
                self.pendingRevealHash = nil
                if commits.contains(where: { $0.hash == reveal }) { self.selectCommit(reveal) }
            }
        }
    }

    func selectCommit(_ hash: String?, replacingSelection: Bool = true) {
        if hash != selectedCommitHash { selectedCommitFile = nil }
        selectedCommitHash = hash
        if replacingSelection {
            selectedCommitHashes = hash.map { [$0] } ?? []
            commitSelectionAnchor = hash
        }
        commitBranches = []
        commitDetailTask?.cancel()
        guard let hash, let rootURL else {
            commitDetailText = nil
            selectedCommitFiles = []
            return
        }
        let existing = repository
        let filePath = historyFilePath.flatMap { relativePath(for: $0) }
        commitDetailTask = Task { [weak self] in
            guard let loader = self?.commitDetails else { return }
            let details = await loader.details(root: rootURL, existing: existing, hash: hash, filePath: filePath)
            guard let self, !Task.isCancelled, self.selectedCommitHash == hash else { return }
            self.commitDetailText = details.text
            self.selectedCommitFiles = details.files
            let branches = await loader.branches(root: rootURL, existing: existing, hash: hash)
            if self.selectedCommitHash == hash { self.commitBranches = branches }
        }
    }

    func selectChange(row: IDEGitListedChange) {
        changeSelection = changeSelection.selecting(row, repositoryRoot: repositoryRoot)
    }

    /// Replaces the selection with one path. A path that is already the primary row keeps its
    /// section. Otherwise the first listed section wins (conflict, then staged, then unstaged).
    func selectChange(_ path: String?) {
        guard let path else {
            changeSelection = changeSelection.selecting(nil, repositoryRoot: repositoryRoot)
            return
        }
        selectChange(row: row(forPath: path))
    }

    /// Arrow keys in the Changes list: one row, replacing the selection. `visible` is display order.
    func moveChangeSelection(by delta: Int, in visible: [IDEGitListedChange]) {
        guard let next = IDEListNeighbor.move(changeSelection.primary, in: visible, by: delta) else { return }
        selectChange(row: next)
    }

    func moveChangeSelection(by delta: Int, in visible: [String]) {
        moveChangeSelection(by: delta, in: visible.map { row(forPath: $0) })
    }

    /// ⌘-click: adds or removes one row, keeping the others. The other section of the same path stays.
    func toggleChangeSelection(row: IDEGitListedChange) {
        changeSelection = changeSelection.toggling(row)
    }

    func toggleChangeSelection(_ path: String) {
        if let existing = changeSelection.rows.first(where: { $0.path == path }) {
            toggleChangeSelection(row: existing)
            return
        }
        toggleChangeSelection(row: row(forPath: path))
    }

    /// ⇧-click or ⇧-arrow. `visible` is the range that may grow: one section, or the whole list.
    func extendChangeSelection(to row: IDEGitListedChange, in visible: [IDEGitListedChange]) {
        changeSelection = changeSelection.extending(to: row, in: visible)
    }

    func extendChangeSelection(to path: String, in visible: [String]) {
        extendChangeSelection(to: row(forPath: path), in: visible.map { row(forPath: $0) })
    }

    /// The listed row for `path`, or an unstaged row when status has not arrived yet.
    private func row(forPath path: String) -> IDEGitListedChange {
        let listed = IDEGitChangeRows.listed(in: changes)
        if let current = changeSelection.primary, current.path == path, listed.isEmpty || listed.contains(current) {
            return current
        }
        let section = listed.first { $0.path == path }?.section ?? .unstaged
        return IDEGitListedChange(section: section, path: path)
    }

    func stage(path: String) {
        stage(paths: [path])
    }

    /// Stages every absolute path that still has an unstaged side, as one command.
    func stage(paths: [String]) {
        let relative = relativePaths(paths, keeping: { $0.unstaged != nil && $0.unstaged != .conflicted })
        guard !relative.isEmpty else { return }
        runGitAction({ try await $0.stage(paths: relative); return "" }, activity: "Staging…")
    }

    func unstage(path: String) {
        unstage(paths: [path])
    }

    /// Unstages every absolute path that has a staged side, as one command.
    func unstage(paths: [String]) {
        var relative = relativePaths(paths, keeping: { $0.staged != nil && $0.staged != .conflicted })
        guard !relative.isEmpty else { return }
        // A staged rename is a deletion of the old path plus an addition of the new one: unstaging
        // only the new path would leave the old one's deletion staged.
        let byPath = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for path in paths {
            guard let change = byPath[path], change.indexCode == "R", let original = change.originalPath,
                  !original.isEmpty, !relative.contains(original) else { continue }
            relative.append(original)
        }
        let toUnstage = relative
        runGitAction({ try await $0.unstage(paths: toUnstage); return "" }, activity: "Unstaging…")
    }

    func stageAll() {
        runGitAction({ try await $0.stageAll(); return "" }, activity: "Staging…")
    }

    func unstageAll() {
        runGitAction({ try await $0.unstageAll(); return "" }, activity: "Unstaging…")
    }

    /// Absolute paths in `paths` that are changes and pass `keeping`, as repository-relative paths.
    private func relativePaths(_ paths: [String], keeping: (IDEGitChange) -> Bool) -> [String] {
        let byPath = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var relative: [String] = []
        for path in paths {
            guard seen.insert(path).inserted, let change = byPath[path], keeping(change) else { continue }
            guard let rel = relativePath(for: path) else { continue }
            relative.append(rel)
        }
        return relative
    }

    /// Commit with the options in `commitOptions`, after the pre-commit checks.
    func commit() {
        requestCommit(options: commitOptions)
    }

    func switchBranch(_ name: String) {
        guard name != currentBranch else { return }
        afterSaving(before: "switching branches") { [self] in
            switchToLocal(name)
        }
    }

    func createBranch(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            fail("Enter a branch name.")
            return
        }
        runGitAction { try await $0.createBranch(trimmed) }
    }

    /// Puts `paths` (absolute) back to their last committed content, discarding staged and unstaged
    /// changes. Files with no committed version (untracked, or staged as new) are left alone and
    /// reported as skipped. `then` receives the absolute paths that were reverted, to reload the
    /// editors that show them; nothing is reverted, and `onFailure` runs, when none qualifies.
    func revert(
        paths: [String],
        then: (@MainActor (Set<String>) -> Void)? = nil,
        onFailure: (@MainActor (String) -> Void)? = nil
    ) {
        let requested = paths.compactMap { path in relativePath(for: path).map { (path, $0) } }
        guard !requested.isEmpty else { return }
        // A staged rename has no committed version under its new name: discarding it puts the old
        // name back and takes the new one out of the index (the file stays, untracked).
        let byPath = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var renames: [GitRenameDiscard] = []
        var plain: [(String, String)] = []
        for item in requested {
            if let change = byPath[item.0], change.indexCode == "R" || change.indexCode == "C",
               let original = change.originalPath, !original.isEmpty {
                renames.append(GitRenameDiscard(newPath: item.1, oldPath: change.indexCode == "R" ? original : nil))
            } else {
                plain.append(item)
            }
        }
        let root = repositoryRoot
        var absoluteByRelative = Dictionary(plain.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for rename in renames {
            if let old = rename.oldPath, let root { absoluteByRelative[old] = (root as NSString).appendingPathComponent(old) }
        }
        let outcome = RevertOutcome()
        let plainPaths = plain, renameList = renames, absolutePaths = absoluteByRelative
        runGitAction({ repo in
            var revertedPaths: [String] = []
            var skippedPaths: [String] = []
            if !plainPaths.isEmpty {
                let result = try await repo.revert(paths: plainPaths.map(\.1))
                revertedPaths += result.reverted
                skippedPaths += result.skipped
            }
            if !renameList.isEmpty {
                try await repo.discardStagedRenames(renameList)
                revertedPaths += renameList.compactMap(\.oldPath)
            }
            outcome.set(Set(revertedPaths.compactMap { absolutePaths[$0] }))
            if revertedPaths.isEmpty && renameList.isEmpty {
                let what = skippedPaths.count == 1 ? "\(skippedPaths[0]) is not" : "None of the \(skippedPaths.count) files are"
                throw GitError.failed(status: 1, stderr: "\(what) in the last commit, so there is nothing to revert to.", stdout: Data())
            }
            let count = revertedPaths.count + renameList.filter { $0.oldPath == nil }.count
            var line = count == 1 && revertedPaths.count == 1 ? "Reverted \(revertedPaths[0])" : (count == 1 ? "Reverted 1 file" : "Reverted \(count) files")
            if !renameList.isEmpty {
                let kept = renameList.map(\.newPath)
                line += kept.count == 1 ? "; \(kept[0]) is kept as an untracked file" : "; \(kept.count) renamed files are kept as untracked files"
            }
            if !skippedPaths.isEmpty {
                line += "; skipped \(skippedPaths.count) not in the last commit"
            }
            return line
        }, activity: "Discarding…", onSuccess: { then?(outcome.value) }, onFailure: onFailure)
    }

    func revert(path: String, then: (@MainActor () -> Void)? = nil, onFailure: (@MainActor (String) -> Void)? = nil) {
        revert(paths: [path], then: { _ in then?() }, onFailure: onFailure)
    }

    func push() {
        runGitAction { try await $0.push() }
    }

    /// Pull (fast-forward only), then push what is left: the "Pull & Push" button of the sync section.
    func pullAndPush() {
        afterSaving(before: "pulling") { [self] in
            runGitAction({
                _ = try await $0.pull()
                return try await $0.push()
            }, journal: "Pull", onSuccess: { [weak self] in
                self?.onWorkingTreeChanged?()
            })
        }
    }

    func pull() {
        afterSaving(before: "pulling") { [self] in
            runGitAction({ try await $0.pull() }, journal: "Pull", onSuccess: { [weak self] in
                self?.onWorkingTreeChanged?()
            })
        }
    }

    /// Exact hit first; otherwise an ignored/untracked ancestor directory covers everything below
    /// it (git reports those collapsed as `dir/`); otherwise a folder holding changes reads as modified.
    func status(for url: URL, isDirectory: Bool) -> IDEGitFileStatus? {
        guard !statuses.isEmpty || !dirtyDirectories.isEmpty else { return nil }
        let path = url.standardizedFileURL.path
        if let exact = statuses[path] { return exact }
        if let repositoryRoot {
            var ancestor = (path as NSString).deletingLastPathComponent
            while ancestor.count > repositoryRoot.count, ancestor.hasPrefix(repositoryRoot) {
                if let status = statuses[ancestor], status == .ignored || status == .untracked {
                    return status
                }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
        }
        if isDirectory, dirtyDirectories.contains(path) { return .modified }
        return nil
    }

    /// The change row for an absolute path, if the last snapshot has one.
    func change(for url: URL) -> IDEGitChange? {
        changeByPath[url.standardizedFileURL.path]
    }

    /// What VoiceOver reads for an explorer row. Folders use the collapsed noun. A file with a
    /// change row uses that row's porcelain noun.
    func explorerNoun(for url: URL, isDirectory: Bool) -> String? {
        IDEGitExplorerNoun.spoken(
            status: status(for: url, isDirectory: isDirectory),
            change: isDirectory ? nil : change(for: url)
        )
    }

    private func apply(_ snapshot: GitSnapshot) {
        if snapshot.statuses != statuses { statuses = snapshot.statuses }
        if snapshot.dirtyDirectories != dirtyDirectories { dirtyDirectories = snapshot.dirtyDirectories }
        if snapshot.repositoryRoot != repositoryRoot { repositoryRoot = snapshot.repositoryRoot }
        if snapshot.currentBranch != currentBranch { currentBranch = snapshot.currentBranch }
        if snapshot.localBranches != localBranches { localBranches = snapshot.localBranches }
        if snapshot.branchInfos != branchInfos { branchInfos = snapshot.branchInfos }
        if snapshot.changes != changes {
            changes = snapshot.changes
            changeByPath = Self.index(changes: snapshot.changes)
            conflictedPaths = Set(snapshot.changes.lazy.compactMap { change in
                change.staged == .conflicted || change.unstaged == .conflicted ? change.path : nil
            })
        }
        if snapshot.sync != sync { sync = snapshot.sync }
        if snapshot.state != repositoryState { repositoryState = snapshot.state }
    }

    /// Runs `proceed` once the unsaved editors of the repository are on disk: at once when there are
    /// none. A file that cannot be written stops the operation, since it would act on stale bytes.
    func afterSaving(before action: String, _ proceed: @escaping @MainActor () -> Void) {
        guard hasUnsavedEditors?() == true else {
            proceed()
            return
        }
        guard let save = saveUnsavedEditors else {
            fail("Save unsaved changes before \(action).")
            return
        }
        let generation = rootGeneration
        Task { [weak self] in
            let failed = await save()
            guard let self, self.rootGeneration == generation else { return }
            guard failed.isEmpty else {
                self.fail("Couldn't save \(failed.joined(separator: ", ")) before \(action).")
                return
            }
            proceed()
        }
    }

    // MARK: - Diff viewer

    /// One side of a diff tab: a version git stores, or the file on disk (empty when it is gone).
    func diffContent(_ source: IDEDiffSource) async -> IDEDiffContent {
        switch source {
        case .text(let text):
            return .text(text)
        case .workingTree(let path):
            return await Task.detached(priority: .userInitiated) {
                guard let data = FileManager.default.contents(atPath: path) else { return IDEDiffContent.text("") }
                return Self.diffContent(of: data, flagsLossyText: true)
            }.value
        case .revision(let revision, let path):
            guard let rootURL else {
                return .failed("This folder is not a Git repository.")
            }
            return await Self.loadRevision(root: rootURL, existing: repository, revision: revision, path: path)
        }
    }

    /// The index blob id of `relativePath`, captured when a diff is loaded and checked again at apply.
    func indexBlobID(relativePath: String) async -> String? {
        guard let rootURL else { return nil }
        guard let repo = try? await IDEGitSupport.repository(for: rootURL, existing: repository, runner: gitRunner) else {
            return nil
        }
        return await repo.indexBlobID(relativePath)
    }

    /// Stages one hunk (or, with `reverse`, unstages it) and refreshes. Returns git's complaint, or nil.
    /// Refuses when the index blob is no longer the one the diff was built from.
    func applyHunk(_ request: GitHunkApply) async -> String? {
        guard let rootURL else {
            return "This folder is not a Git repository."
        }
        do {
            let repo = try await IDEGitSupport.repository(for: rootURL, existing: repository, runner: gitRunner)
            let gitDirectory = repo.gitDirectory
            guard await confirmTrusted(repo) else { return Self.untrustedMessage }
            try await GitMutationLane.shared.perform(gitDirectory: gitDirectory) {
                await self.invalidateForMutation()
                try Task.checkCancellation()
                try await repo.applyHunk(request)
            }
            refresh()
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return IDEGitSupport.describe(error)
        }
    }

    /// `path` (absolute) relative to the repository root, or nil outside it.
    func repositoryRelativePath(for path: String) -> String? {
        relativePath(for: path)
    }

    nonisolated private static func loadRevision(root: URL, existing: GitRepository?, revision: GitRevision, path: String) async -> IDEDiffContent {
        do {
            let repo = try await IDEGitSupport.repository(for: root, existing: existing)
            guard let data = try await repo.fileContents(at: revision, path: path) else { return .text("") }
            return diffContent(of: data)
        } catch {
            return .failed(IDEGitSupport.describe(error))
        }
    }

    /// Text, unless a NUL in the first 8 KB says it is binary (git's own test).
    nonisolated static func diffContent(of data: Data, flagsLossyText: Bool = false) -> IDEDiffContent {
        if data.prefix(8_000).contains(0) { return .binary }
        if let text = String(data: data, encoding: .utf8) { return .text(text) }
        let lossy = String(decoding: data, as: UTF8.self)
        // Only the working tree can be written back, so only it needs to say the text is not exact.
        return flagsLossyText ? .lossyText(lossy) : .text(lossy)
    }

    /// Runs `action` against the repository off the main actor and reports its one-line outcome.
    /// A `network` action (fetch, pull, push) runs with the askpass credential helper and reports
    /// progress; only one runs at a time, and it is not cancelled by a local command.
    func runGitAction(
        _ action: @escaping @Sendable (GitRepository) async throws -> String,
        network: Bool = false,
        credentials: Bool = false,
        activity: String? = nil,
        // A title records the operation in the undo history when it moves a branch or HEAD
        // (`GitRepository.journaled`); nil for what never does (staging, fetching, switching).
        journal journalTitle: String? = nil,
        onSuccess: (@MainActor () -> Void)? = nil,
        onFailure: (@MainActor (String) -> Void)? = nil,
        // Runs instead of the other two when the action is cancelled or its project went away,
        // for a caller that is waiting on the outcome.
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        guard let rootURL else {
            onCancel?()
            return
        }
        if network {
            networkBusyCount += 1
            isNetworkBusy = true
        }
        busyCount += 1
        isBusy = true
        let activityCaption = activity
        actionStatus = activityCaption ?? ""
        actionFailed = false
        let existing = repository
        let runner = gitRunner
        let retention: TimeInterval? = IDEGitPreferences.keepsRecoveryReferences
            ? TimeInterval(IDEGitPreferences.recoveryRetentionDays) * 24 * 3600 : nil
        let body: @Sendable (GitRepository) async throws -> String = journalTitle.map { title in
            { @Sendable repo in try await repo.journaled(title, retention: retention) { try await action(repo) } }
        } ?? action
        let environment = (network || credentials) ? IDEGitAskPassServer.shared.environment(session: askPassSession) : nil
        var progress: GitProgressHandler?
        if network {
            progress = { [weak self] value in
                Task { @MainActor in self?.networkProgress = value }
            }
        }
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else {
                onCancel?()
                return
            }
            defer {
                self.mutationTasks[taskID] = nil
                self.networkTasks[taskID] = nil
                self.busyCount -= 1
                self.isBusy = self.busyCount > 0
                if network {
                    self.networkBusyCount = max(0, self.networkBusyCount - 1)
                    self.isNetworkBusy = self.networkBusyCount > 0
                    if !self.isNetworkBusy { self.networkProgress = nil }
                }
            }
            do {
                let repo = try await IDEGitSupport.repository(for: rootURL, existing: existing, runner: runner)
                var configured = repo
                if let environment { configured = configured.withNetwork(environment) }
                if let progress { configured = configured.withProgress(progress) }
                let operation = configured
                guard await self.confirmTrusted(repo) else { throw GitError.invalidRequest(Self.untrustedMessage) }
                let reported: String
                if network {
                    // No lane: a stalled remote must not hold Stage and Commit. The task is the
                    // handle `cancelNetworkActions()` cancels; cancelling it ends the git process.
                    self.invalidateForMutation(ifRoot: rootURL)
                    try Task.checkCancellation()
                    reported = try await body(operation)
                } else {
                    // The lane's body runs in a task of its own: closing the window (`setRoot`)
                    // cancels this one, and a commit or rebase that is already running must finish
                    // rather than be killed with its index half written. Only what follows
                    // (callbacks, refresh) is skipped for a window that moved on.
                    let lane = Task.detached { [gitDirectory = repo.gitDirectory] () -> String in
                        try await GitMutationLane.shared.perform(gitDirectory: gitDirectory) {
                            await self.invalidateForMutation(ifRoot: rootURL)
                            return try await body(operation)
                        }
                    }
                    reported = try await lane.value
                }
                // Cancel can arrive once an update is past its download, which then finishes
                // (`GitRepository.pull`): this window says what happened rather than nothing.
                guard !Task.isCancelled || (network && self.rootURL == rootURL) else {
                    onCancel?()
                    return
                }
                self.repository = repo
                self.noteRefsChanged()
                let line = IDEGitSupport.statusLine(reported)
                if !line.isEmpty {
                    self.actionStatus = line
                    self.actionFailed = false
                    onActionReport?(line, false)
                } else if let activityCaption, self.actionStatus == activityCaption {
                    self.actionStatus = ""
                }
                onSuccess?()
                self.refresh()
                if journalTitle != nil { self.reloadOperationJournal() }
            } catch is CancellationError {
                self.noteNetworkCancelled(network: network, activity: activityCaption, root: rootURL)
                onCancel?()
                return
            } catch {
                guard !Task.isCancelled else {
                    self.noteNetworkCancelled(network: network, activity: activityCaption, root: rootURL)
                    onCancel?()
                    return
                }
                // A rebase or merge that stopped on a conflict moved refs and left state behind.
                self.noteRefsChanged()
                self.refresh()
                self.actionStatus = IDEGitSupport.describe(error)
                self.actionFailed = true
                onActionReport?(self.actionStatus, true)
                onFailure?(self.actionStatus)
            }
        }
        mutationTasks[taskID] = task
        if network { networkTasks[taskID] = task }
    }

    /// Stops the fetch, update or push that is running (Cancel in the Changes tab). The git process
    /// gets SIGTERM; a local action in progress is not touched.
    func cancelNetworkActions() {
        for task in networkTasks.values { task.cancel() }
    }

    /// A cancelled network action is neither a success nor a failure: say so once, if this window
    /// is still on the project it started in.
    private func noteNetworkCancelled(network: Bool, activity: String?, root: URL) {
        guard network, rootURL == root else { return }
        refresh()
        actionStatus = "Cancelled"
        actionFailed = false
    }

    /// Starts a mutation: an in-flight status from before it must not apply. Skipped when the
    /// window has moved to another project (a commit that outlived its window).
    func invalidateForMutation(ifRoot root: URL) {
        guard rootURL == root else { return }
        invalidateForMutation()
    }

    static let untrustedMessage = "Nothing was done: you chose not to trust this repository. Try again to be asked."

    /// True when `repo` may be changed: it names no program to run, or the user trusted it (now, or
    /// before). Staging runs clean filters and committing runs hooks, so a repository that came from
    /// elsewhere gets one question first, listing what would run. Reading never needs the answer.
    func confirmTrusted(_ repo: GitRepository) async -> Bool {
        let root = repo.root
        if gitTrust.isTrusted(root) { return true }
        if let pending = trustPrompt { return await pending.value }
        // Not knowing what would run is not "nothing".
        guard let exposure = try? await repo.executableExposure() else {
            return false
        }
        if exposure.isEmpty { return true }
        if let pending = trustPrompt { return await pending.value }
        let store = gitTrust
        let task = Task { @MainActor [weak self] () -> Bool in
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let answer = TrustAnswer(continuation)
                guard let self else { return answer.resolve(false) }
                self.sheets.present(.confirm(IDEGitConfirmation(
                    title: "Trust This Repository?",
                    message: Self.trustMessage(exposure),
                    confirmTitle: "Trust and Continue",
                    action: {
                        store.setTrusted(true, for: root)
                        answer.resolve(true)
                    },
                    onCancel: { answer.resolve(false) }
                )))
            }
        }
        trustPrompt = task
        let result = await task.value
        trustPrompt = nil
        return result
    }

    static func trustMessage(_ exposure: [GitExecutableExposure]) -> String {
        let shown = exposure.prefix(8).map { item in
            item.kind == .hook ? "• hook \(item.name)" : "• \(item.name)"
        }
        let more = exposure.count > 8 ? ["• and \(exposure.count - 8) more"] : []
        return "Staging, committing, switching branches and syncing in this repository run programs that its "
            + "own files name:\n\n" + (shown + more).joined(separator: "\n")
            + "\n\nContinue only if you trust where this repository came from."
    }

    /// The draft is written a moment after typing stops; an amend's message is the last commit's, not a draft.
    private func scheduleDraftSave() {
        guard !isRestoringDraft else { return }
        draftSaveTask?.cancel()
        draftSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.flushDraft()
        }
    }

    /// Writes the draft of the current root now (before the root changes, and after a commit).
    func flushDraft() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard let root = rootURL?.path, !commitOptions.amend else { return }
        commitDrafts.save(commitMessage, for: root)
    }

    /// What a successful commit leaves behind in the panel.
    func resetAfterCommit() {
        commitMessage = ""
        changeSelection = changeSelection.selecting(nil, repositoryRoot: repositoryRoot)
        commitOptions.amend = false
        commitOptions.pushAfter = false
        flushDraft()
    }

    /// Reports a result the model decided itself (nothing to do, for instance) like an action's outcome.
    func succeed(_ message: String) {
        actionStatus = message
        actionFailed = false
        onActionReport?(message, false)
    }

    /// Puts `message` where a failed action's message goes, for refusals the model decides itself.
    func fail(_ message: String) {
        actionStatus = message
        actionFailed = true
        onActionReport?(message, true)
    }

    /// The repository path of the entry `absolutePath` names, or nil outside the repository.
    ///
    /// Nothing inside the repository is resolved: a symlink is its own entry, and following it (or a
    /// folder that has become a link) would make Discard or Stage act on a different file. Only the
    /// way *to* the repository may differ in spelling (`/var` and `/private/var`, a link to the root).
    private func relativePath(for absolutePath: String) -> String? {
        guard let repositoryRoot else { return nil }
        if let relative = IDEGitSupport.relativePath(for: absolutePath, repositoryRoot: repositoryRoot) {
            return relative
        }
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let root = resolved(repositoryRoot)
        // The outermost ancestor that is the repository root; what follows it is kept as written.
        var prefix = "/"
        let components = (absolutePath as NSString).pathComponents.dropFirst()
        for index in components.indices {
            prefix = (prefix as NSString).appendingPathComponent(components[index])
            guard resolved(prefix) == root else { continue }
            let rest = components[components.index(after: index)...]
            return rest.isEmpty ? "." : rest.joined(separator: "/")
        }
        // A link from outside into a folder of the repository: resolve the parent, never the entry.
        let entry = (absolutePath as NSString).lastPathComponent
        let parent = resolved((absolutePath as NSString).deletingLastPathComponent)
        return IDEGitSupport.relativePath(for: (parent as NSString).appendingPathComponent(entry), repositoryRoot: root)
    }

    // MARK: - Loading

    struct GitSnapshot: Sendable {
        var statuses: [String: IDEGitFileStatus] = [:]
        var dirtyDirectories: Set<String> = []
        var repositoryRoot: String?
        var currentBranch: String?
        /// The commit HEAD names; nil on an unborn branch.
        var headCommit: String?
        var localBranches: [String] = []
        var branchInfos: [GitBranch] = []
        var changes: [IDEGitChange] = []
        var sync: GitSyncStatus?
        var state = GitRepositoryState(head: .unknown)
    }

    struct HistoryLoad: Sendable {
        var commits: [GitCommit] = []
        var graphs: [GitGraphRow] = []
        var branches: [String] = []
        var authors: [String] = []
    }

    private static func present(_ history: HistoryLoad) -> [IDEGitCommit] {
        history.commits.enumerated().map { index, commit in
            IDEGitCommit(commit, graph: history.graphs.indices.contains(index) ? history.graphs[index] : nil)
        }
    }

    enum LoadOutcome: Sendable {
        case unavailable
        case cancelled
        case failed(String)
        case loaded(GitRepository, GitSnapshot, [GitStatusEntry], GitRepositoryState, [GitBranch])
    }

    /// Status without `--ignored`. A thrown status keeps the caller's snapshot. Discover returning
    /// "not a repository" is `.unavailable`. Cancellation is not a failure.
    nonisolated private static func loadSnapshot(
        root: URL, existing: GitRepository?, runner: any GitRunning
    ) async -> LoadOutcome {
        if Task.isCancelled { return .cancelled }
        let repo: GitRepository
        do {
            repo = try await IDEGitSupport.repository(for: root, existing: existing, runner: runner)
        } catch is CancellationError {
            return .cancelled
        } catch let error as GitError where isDiscoveryMiss(error) {
            return .unavailable
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(IDEGitSupport.describe(error))
        }
        let entries: [GitStatusEntry]
        do {
            entries = try await repo.status(includingIgnored: false)
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(IDEGitSupport.describe(error))
        }
        if Task.isCancelled { return .cancelled }
        // The branch name is in .git/HEAD (an unborn branch has a name and no commit); only a
        // detached or unusual HEAD needs git to spell it. One rev-parse gives the commit.
        let state = repo.state()
        let branch: String?
        if case .branch(let name) = state.head { branch = name } else { branch = await repo.currentBranch() }
        let headCommit = await repo.headCommit()
        var snapshot = parse(entries: entries, toplevel: repo.root.standardizedFileURL.path, branch: branch)
        snapshot.headCommit = headCommit
        let infos = (try? await repo.branchList()) ?? []
        snapshot.branchInfos = infos
        snapshot.localBranches = infos
            .compactMap { $0.kind == .local ? $0.name : nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        snapshot.state = state
        return .loaded(repo, snapshot, entries, snapshot.state, infos)
    }

    nonisolated private static func isDiscoveryMiss(_ error: GitError) -> Bool {
        if case .notARepository = error { return true }
        return false
    }

    nonisolated private static func loadHistory(
        root: URL,
        existing: GitRepository?,
        branch: String?,
        author: String?,
        search: String,
        filePath: String? = nil,
        includeAuthors: Bool = true,
        since: Date? = nil,
        paths: [String] = [],
        limit: Int = 300
    ) async -> (repository: GitRepository?, history: HistoryLoad) {
        guard let repo = try? await IDEGitSupport.repository(for: root, existing: existing) else {
            return (nil, HistoryLoad())
        }
        var history = HistoryLoad()
        let scope: GitLogScope = if let branch, !branch.isEmpty { .branch(branch) } else { .all }
        let grep = search.isEmpty ? nil : search
        if let commits = try? await repo.log(
            scope: scope, grep: grep, author: author, path: filePath, paths: paths, since: since, limit: limit
        ) {
            history.commits = commits
            // Filtered logs drop ancestors, so their lanes would dangle; show plain rows instead.
            if author == nil && search.isEmpty && filePath == nil && since == nil && paths.isEmpty {
                var layout = GitGraphLayout()
                history.graphs = layout.append(commits)
            }
        }
        if let refs = try? await repo.branches() {
            history.branches = refs.map(\.name)
        }
        if includeAuthors {
            history.authors = (try? await repo.authors()) ?? []
        }
        return (repo, history)
    }

    /// The commit, or with `filePath` just that file's change in it. A file's diff can be empty
    /// for a commit that changed it under an older name; the whole commit is shown then.
    nonisolated private static func loadBlame(
        root: URL, existing: GitRepository?, relativePath: String, contents: Data, options: GitBlameOptions
    ) async -> [GitBlameLine]? {
        guard let repo = try? await IDEGitSupport.repository(for: root, existing: existing) else { return nil }
        return try? await repo.blame(relativePath: relativePath, contents: contents, options: options)
    }

    nonisolated private static func loadBlame(
        root: URL, existing: GitRepository?, relativePath: String, revision: String, options: GitBlameOptions
    ) async -> [GitBlameLine]? {
        guard let repo = try? await IDEGitSupport.repository(for: root, existing: existing) else { return nil }
        return try? await repo.blame(relativePath: relativePath, revision: revision, options: options)
    }

    nonisolated private static func loadHead(root: URL, existing: GitRepository?, relativePath: String) async -> (found: Bool, data: Data?) {
        guard let repo = try? await IDEGitSupport.repository(for: root, existing: existing) else { return (false, nil) }
        do {
            return (true, try await repo.fileContents(at: .head, path: relativePath))
        } catch {
            return (false, nil)
        }
    }

    nonisolated static func parse(entries: [GitStatusEntry], toplevel: String, branch: String?) -> GitSnapshot {
        var snapshot = GitSnapshot(repositoryRoot: toplevel, currentBranch: branch)
        var changeMap: [String: IDEGitChange] = [:]
        for entry in entries {
            var relative = entry.path
            if relative.hasSuffix("/") { relative.removeLast() }
            let path = Self.join(toplevel, relative)
            if entry.isIgnored {
                snapshot.statuses[path] = .ignored
                continue
            }
            // `AA`, `DD`, `AU`, `UD`…: git's unmerged pairs, whatever letters they carry.
            let staged = entry.isConflicted ? IDEGitFileStatus.conflicted : statusFromIndexChar(entry.indexCode)
            let unstaged = entry.isConflicted ? IDEGitFileStatus.conflicted : statusFromWorkTreeChar(entry.worktreeCode)
            let combined = combinedStatus(staged: staged, unstaged: unstaged)
            if let combined {
                snapshot.statuses[path] = combined
                if combined != .ignored {
                    markDirty(relative: relative, toplevel: toplevel, snapshot: &snapshot)
                    if staged != nil || unstaged != nil {
                        changeMap[path] = IDEGitChange(
                            path: path,
                            relativePath: relative,
                            staged: staged,
                            unstaged: unstaged,
                            originalPath: entry.originalPath,
                            indexCode: entry.indexCode,
                            worktreeCode: entry.worktreeCode
                        )
                    }
                }
            }
        }
        snapshot.changes = changeMap.values.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
        return snapshot
    }

    nonisolated private static func index(changes: [IDEGitChange]) -> [String: IDEGitChange] {
        var index: [String: IDEGitChange] = [:]
        index.reserveCapacity(changes.count)
        for change in changes { index[change.path] = change }
        return index
    }

    /// The index column (X) of a porcelain pair. `?` and `!` never reach here as a staged side: an
    /// untracked or ignored file has nothing in the index.
    nonisolated private static func statusFromIndexChar(_ char: Character) -> IDEGitFileStatus? {
        switch char {
        case " ", "?", "!": return nil
        case "A": return .added
        case "U": return .conflicted
        case "M", "D", "R", "C", "T": return .modified
        // A letter a newer git adds: show it as a change rather than hide it.
        default: return .modified
        }
    }

    /// The work-tree column (Y) of a porcelain pair.
    nonisolated private static func statusFromWorkTreeChar(_ char: Character) -> IDEGitFileStatus? {
        switch char {
        case " ": return nil
        case "?": return .untracked
        case "!": return .ignored
        case "A": return .added
        case "U": return .conflicted
        case "M", "D", "R", "C", "T": return .modified
        default: return .modified
        }
    }

    nonisolated private static func combinedStatus(staged: IDEGitFileStatus?, unstaged: IDEGitFileStatus?) -> IDEGitFileStatus? {
        if unstaged == .ignored || staged == .ignored { return .ignored }
        if unstaged == .conflicted || staged == .conflicted { return .conflicted }
        if unstaged == .untracked { return .untracked }
        if staged == .added || unstaged == .added { return .added }
        if staged != nil || unstaged != nil { return .modified }
        return nil
    }

    /// `toplevel/relative`, without the bridging `NSString.appendingPathComponent` costs per entry.
    nonisolated private static func join(_ toplevel: String, _ relative: String) -> String {
        toplevel.hasSuffix("/") ? toplevel + relative : toplevel + "/" + relative
    }

    /// Marks every folder above `relative` (and the repository root) as holding a change. It walks
    /// up from the deepest folder and stops at one that is already marked: its own ancestors were
    /// marked when it was, so a folder with a hundred changed files is visited once, not a hundred times.
    nonisolated private static func markDirty(relative: String, toplevel: String, snapshot: inout GitSnapshot) {
        var end = relative.endIndex
        while let slash = relative[..<end].lastIndex(of: "/") {
            let folder = join(toplevel, String(relative[..<slash]))
            if !snapshot.dirtyDirectories.insert(folder).inserted { break }
            end = slash
        }
        snapshot.dirtyDirectories.insert(toplevel)
    }
}
