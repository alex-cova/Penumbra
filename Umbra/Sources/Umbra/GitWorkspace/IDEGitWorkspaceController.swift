import Foundation
import GitIntelligence
import Observation

/// What the Git workspace asks of its window. It reads the repository through `gitStatus` (which stays
/// authoritative for status, refs and every mutation) and otherwise only needs to leave itself and to
/// open a shell.
@MainActor
protocol IDEGitWorkspaceHost: IDEProjectRoot {
    var gitStatus: IDEGitStatusModel { get }
    var mode: IDEWindowModeController { get }
    /// Back to the editor.
    func leaveGitWorkspace()
    /// A terminal in the repository, in Terminal mode.
    func openTerminalForGitWorkspace(at url: URL)
    /// Opens (or copies the link of) a commit on the hosting site.
    func openCommitOnWebForGitWorkspace(_ hash: String, copy: Bool)
    /// Back to the editor with the Changes tab showing.
    func showChangesForGitWorkspace()
}

/// One window's Git workspace: the destination the sidebar shows, the graph's selection and filters,
/// and the pane layout, remembered per repository. Everything that reads or changes the repository goes
/// through `IDEGitStatusModel`, so there is no second runner, watcher or mutation lane.
///
/// Owned by `IDEWorkspace` as `gitWorkspace`; the window mode that shows it is `IDEWindowMode.git`.
@MainActor
@Observable
final class IDEGitWorkspaceController {
    var destination: IDEGitWorkspaceDestination = .history {
        didSet { if oldValue != destination { noteLayoutChanged() } }
    }
    /// The commit the inspector shows. Independent of the History tab's selection, so the two views do
    /// not move each other.
    var selectedCommitHash: String? {
        didSet { if oldValue != selectedCommitHash { noteLayoutChanged() } }
    }
    /// Every selected row: one for a plain click, several for a ⌘ or ⇧ selection.
    var selectedCommitHashes: Set<String> = []
    var sidebarFilter = ""
    var searchText = ""
    var branchFilter: String? {
        didSet { if oldValue != branchFilter { noteLayoutChanged() } }
    }
    var authorFilter: String? {
        didSet { if oldValue != authorFilter { noteLayoutChanged() } }
    }

    var sidebarWidth = IDEGitWorkspaceLayoutState.defaultSidebarWidth {
        didSet { if oldValue != sidebarWidth { noteLayoutChanged() } }
    }
    var inspectorWidth = IDEGitWorkspaceLayoutState.defaultInspectorWidth {
        didSet { if oldValue != inspectorWidth { noteLayoutChanged() } }
    }
    var showsSidebar = true {
        didSet { if oldValue != showsSidebar { noteLayoutChanged() } }
    }
    var showsInspector = true {
        didSet { if oldValue != showsInspector { noteLayoutChanged() } }
    }

    /// Bumped each time the workspace is shown, so a view can refresh what it caches.
    private(set) var presentationCount = 0
    /// Bumped when a repository's remembered layout has been applied, so the split panes reopen at its widths.
    private(set) var layoutLoadCount = 0

    @ObservationIgnored private weak var host: (any IDEGitWorkspaceHost)?
    @ObservationIgnored private var loadedRepositoryKey: String?
    @ObservationIgnored private var isLoadingLayout = false
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func attach(host: any IDEGitWorkspaceHost) {
        self.host = host
        history.repository = { [weak self] in await self?.currentRepository() }
        inspector.repository = { [weak self] in await self?.currentRepository() }
        inspector.branchesProvider = { [weak self] hash in
            guard let self, let host = self.host, let root = host.projectRootURL else { return [] }
            return await host.gitStatus.commitDetails.branches(root: root, existing: host.gitStatus.repository, hash: hash)
        }
    }

    // MARK: - History

    /// The commit list; reloaded when refs change (see `IDEGitHistoryView`), never on a save or a stage.
    let history = IDEGitHistoryStore(repository: { nil })
    /// What the inspector shows for the selection.
    let inspector = IDEGitInspectorModel()
    /// The repository's worktrees, read when the workspace shows and when refs change.
    private(set) var worktrees: [GitWorktree] = []
    /// Each worktree's changed-file count by path, and the paths an agent chat created.
    private(set) var worktreeStates: [String: GitWorktreeState] = [:]
    private(set) var agentWorktreePaths: Set<String> = []
    /// Sidebar nodes that are open (sections, remotes, folders). Not remembered across launches.
    var expandedRefNodes: Set<String> = [IDEGitRefTree.localID, IDEGitRefTree.remoteID]
    /// Moves the graph to a commit; the table acts on a request it has not seen.
    private(set) var scrollRequest: IDEGitGraphScrollRequest?
    @ObservationIgnored private var scrollToken: UInt64 = 0

    private func currentRepository() async -> GitRepository? {
        guard let host, let root = host.projectRootURL else { return nil }
        return try? await IDEGitSupport.repository(for: root, existing: host.gitStatus.repository)
    }

    /// Reads what the model loads lazily and the sidebar lists: tags, remotes, stashes and worktrees.
    func reloadRefLists() {
        guard let gitStatus = host?.gitStatus, gitStatus.isRepository else { return }
        gitStatus.loadTags()
        gitStatus.loadRemotes()
        gitStatus.loadStashes()
        gitStatus.loadSubmodules()
        reloadWorktrees()
    }

    func reloadWorktrees() {
        Task { @MainActor [weak self] in
            guard let self, let repo = await self.currentRepository() else { return }
            let trees = (try? await repo.worktreeList()) ?? []
            self.worktrees = trees
            self.agentWorktreePaths = Set(IDEAgentWorktreeStore.default().records().map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
            let states = await repo.worktreeStates(trees)
            self.worktreeStates = states
        }
    }

    /// Branch name to the folder of another worktree that has it checked out (the main checkout is not one).
    var worktreeBranches: [String: String] {
        let current = host?.gitStatus.repositoryRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var result: [String: String] = [:]
        for tree in worktrees where !tree.isBare {
            guard let branch = tree.branch, URL(fileURLWithPath: tree.path).standardizedFileURL.path != current else { continue }
            result[branch] = tree.path
        }
        return result
    }

    /// Loads pages until `hash` is in the list, selects it and scrolls to it.
    func reveal(_ hash: String) {
        Task { @MainActor [weak self] in
            guard let self, await self.history.ensureLoaded(hash) else { return }
            self.select(commit: hash)
            self.scrollToken &+= 1
            self.scrollRequest = IDEGitGraphScrollRequest(id: hash, centered: true, token: self.scrollToken)
        }
    }

    func showChangesInEditor() {
        host?.showChangesForGitWorkspace()
    }

    func openCommitOnWeb(_ hash: String, copy: Bool) {
        host?.openCommitOnWebForGitWorkspace(hash, copy: copy)
    }

    var gitStatus: IDEGitStatusModel? { host?.gitStatus }

    /// Whether the window has a repository to show.
    var hasRepository: Bool { host?.gitStatus.isRepository ?? false }

    // MARK: - Presenting

    /// Whether the menu, palette and toolbar offer the workspace: the preview setting is on and the
    /// window has a repository.
    var isAvailable: Bool { IDEGitPreferences.workspaceEnabled && hasRepository }

    var isShown: Bool { host?.mode.isGitMode ?? false }

    /// Covers the window with the workspace. Does nothing when it is not available.
    func show() {
        guard isAvailable else { return }
        host?.mode.showGitMode()
    }

    func toggle() {
        if isShown { host?.mode.showEditorMode() } else { show() }
    }

    /// Called when the workspace becomes visible: loads the layout remembered for this repository, once
    /// per repository.
    func didShow() {
        presentationCount += 1
        reloadRefLists()
        guard let root = host?.gitStatus.repositoryRootPath else { return }
        loadLayout(repositoryKey: IDEGitRevisionFiles.repositoryKey(root))
    }

    /// Takes the layout remembered for `repositoryKey`, once per repository; later changes are saved
    /// under it.
    func loadLayout(repositoryKey key: String) {
        guard key != loadedRepositoryKey else { return }
        loadedRepositoryKey = key
        apply(IDEGitWorkspaceLayoutState.load(repositoryKey: key, defaults: defaults))
        layoutLoadCount += 1
    }

    func leave() {
        host?.leaveGitWorkspace()
    }

    func openTerminal(at url: URL) {
        host?.openTerminalForGitWorkspace(at: url)
    }

    func openTerminal() {
        guard let root = host?.projectRootURL else { return }
        host?.openTerminalForGitWorkspace(at: root)
    }

    // MARK: - Selection

    func select(commit hash: String?, replacingSelection: Bool = true) {
        selectedCommitHash = hash
        history.keepLoaded = hash
        if replacingSelection { selectedCommitHashes = hash.map { [$0] } ?? [] }
    }

    // MARK: - Layout persistence

    var layoutState: IDEGitWorkspaceLayoutState {
        IDEGitWorkspaceLayoutState(
            destination: destination, sidebarWidth: sidebarWidth, inspectorWidth: inspectorWidth,
            showsSidebar: showsSidebar, showsInspector: showsInspector,
            selectedCommit: selectedCommitHash, branchFilter: branchFilter, authorFilter: authorFilter
        )
    }

    func apply(_ state: IDEGitWorkspaceLayoutState) {
        isLoadingLayout = true
        defer { isLoadingLayout = false }
        destination = state.destination
        sidebarWidth = state.sidebarWidth
        inspectorWidth = state.inspectorWidth
        showsSidebar = state.showsSidebar
        showsInspector = state.showsInspector
        branchFilter = state.branchFilter
        authorFilter = state.authorFilter
        select(commit: state.selectedCommit)
    }

    private func noteLayoutChanged() {
        guard !isLoadingLayout, let key = loadedRepositoryKey else { return }
        layoutState.save(repositoryKey: key, defaults: defaults)
    }
}
