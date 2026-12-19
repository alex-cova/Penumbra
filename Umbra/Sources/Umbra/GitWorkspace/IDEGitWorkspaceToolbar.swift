import GitIntelligence
import SwiftUI

/// What the toolbar's buttons may do, kept pure so the rules are tested without a window.
enum IDEGitToolbarRules {
    /// Undo takes the last commit back (soft), so it is offered only while that commit has not left this
    /// Mac: the branch is ahead of its upstream, or has none.
    static func canUndoCommit(currentBranch: GitBranch?, sync: GitSyncStatus?, hasHead: Bool) -> Bool {
        guard hasHead, let currentBranch else { return false }
        if currentBranch.upstream == nil || currentBranch.upstreamIsGone { return true }
        return (sync?.ahead ?? currentBranch.ahead) > 0
    }

    /// "↑2 ↓1", or nil when there is nothing to send or fetch.
    static func syncText(ahead: Int, behind: Int) -> String? {
        let parts = [ahead > 0 ? "↑\(ahead)" : nil, behind > 0 ? "↓\(behind)" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// The row above the cards: back to the editor, the branch, the remote actions, merge and rebase, undo,
/// a terminal, and the panes' toggles.
struct IDEGitWorkspaceToolbar: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var showsBranches = false

    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }
    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    private var currentBranch: GitBranch? { gitStatus.branchInfos.first(where: \.isCurrent) }
    private var otherBranches: [GitBranch] { gitStatus.branchInfos.filter { !$0.isCurrent && !$0.name.hasSuffix("/HEAD") } }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitWorkspaceToolbar")
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Button { controller.leave() } label: { Label("Editor", systemImage: "chevron.left") }
                .help("Back to the editor")
                .accessibilityLabel("Back to editor")
            repositoryMenu
            branchButton
            Divider().frame(height: 18)
            action("arrow.triangle.2.circlepath", "Fetch", enabled: !gitStatus.isNetworkBusy) { gitStatus.fetch() }
            action("arrow.down.to.line", "Pull", badge: IDEGitToolbarRules.syncText(ahead: 0, behind: syncBehind), enabled: !gitStatus.isNetworkBusy) {
                gitStatus.requestUpdate()
            }
            action("arrow.up.to.line", "Push", badge: IDEGitToolbarRules.syncText(ahead: syncAhead, behind: 0), enabled: !gitStatus.isNetworkBusy) {
                gitStatus.requestPush()
            }
            Divider().frame(height: 18)
            mergeMenu
            action("plus.circle", "Branch") { gitStatus.requestNewBranchPrompt(from: gitStatus.currentBranch) }
            action("arrow.uturn.backward", "Undo", enabled: canUndo || latestUndoable != nil) {
                if let record = latestUndoable { gitStatus.requestUndo(record) } else { gitStatus.undoLastCommit() }
            }
            .help(latestUndoable.map { "Undo \($0.title)… (what it would do is shown first)" } ?? "Undo the last commit, keeping its changes")
            action("terminal", "Terminal") { controller.openTerminal() }
            Spacer(minLength: IDEAppearance.Spacing.md)
            progress
            @Bindable var controller = controller
            Toggle(isOn: $controller.showsSidebar) { Image(systemName: "sidebar.left") }
                .toggleStyle(.button)
                .help("Show or hide the sidebar")
                .accessibilityLabel("Sidebar")
            Toggle(isOn: $controller.showsInspector) { Image(systemName: "sidebar.right") }
                .toggleStyle(.button)
                .help("Show or hide the inspector")
                .accessibilityLabel("Inspector")
        }
        .buttonStyle(.borderless)
        .font(IDEAppearance.Typography.caption)
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(height: 40)
    }

    /// Switch to another repository: the ones in open windows (it comes forward), favorites and recents
    /// (each in a window of its own). Every window keeps its own Git state, selection and drafts.
    private var repositoryMenu: some View {
        let root = workspace.project.rootURL
        let sections = IDEGitRepositoryDirectory.sections(
            openRoots: IDEWindowRegistry.shared.workspaces.compactMap { $0.project.rootURL },
            favorites: IDEGitFavoriteRepositories.all(),
            recents: workspace.recents.projects,
            current: root)
        return Menu {
            repositorySection("Open Windows", sections.open)
            repositorySection("Favorites", sections.favorites)
            repositorySection("Recent", sections.recents)
            if !sections.isEmpty { Divider() }
            if let root {
                Button(IDEGitFavoriteRepositories.contains(root) ? "Remove \(root.lastPathComponent) from Favorites" : "Add \(root.lastPathComponent) to Favorites") {
                    IDEGitFavoriteRepositories.toggle(root)
                }
            }
            Button("Open Folder…") { IDEWindowRegistry.shared.chooseFolder(from: .window(workspace.windowID)) }
        } label: {
            Label(root?.lastPathComponent ?? "Repository", systemImage: "folder")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch repository")
        .accessibilityLabel("Repositories")
    }

    @ViewBuilder
    private func repositorySection(_ title: String, _ entries: [IDEGitRepositoryEntry]) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries) { entry in
                    Button {
                        IDEGitRepositoryOpening.open(entry.url)
                    } label: {
                        Text(entry.isCurrent ? "✓ \(entry.name)" : entry.isFavorite ? "★ \(entry.name)" : entry.name)
                        Text(entry.location)
                    }
                    .disabled(entry.isCurrent)
                }
            }
        }
    }

    private var syncAhead: Int { gitStatus.sync?.ahead ?? currentBranch?.ahead ?? 0 }
    private var syncBehind: Int { gitStatus.sync?.behind ?? currentBranch?.behind ?? 0 }

    /// The newest operation Umbra recorded that has not been taken back (an undo is not itself undone
    /// from here; the Undo History lists those).
    private var latestUndoable: GitOperationRecord? {
        gitStatus.operationJournal.first { $0.undoneAt == nil && !$0.title.hasPrefix("Undo:") }
    }

    private var canUndo: Bool {
        IDEGitToolbarRules.canUndoCommit(currentBranch: currentBranch, sync: gitStatus.sync, hasHead: gitStatus.headCommitHash != nil)
            && !gitStatus.isBusy
    }

    private var branchButton: some View {
        Button { showsBranches = true } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                Text(gitStatus.currentBranch ?? "Detached HEAD").fontWeight(.semibold)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
        }
        .popover(isPresented: $showsBranches, arrowEdge: .bottom) { IDEGitBranchPopup(isPresented: $showsBranches) }
        .help("Switch, create and update branches")
        .accessibilityLabel("Branch \(gitStatus.currentBranch ?? "detached HEAD")")
    }

    private var mergeMenu: some View {
        Menu {
            Section("Merge into \(gitStatus.currentBranch ?? "HEAD")") {
                ForEach(otherBranches.prefix(40), id: \.name) { branch in
                    Button(branch.name) { gitStatus.merge(branch.name) }
                }
            }
            Section("Rebase \(gitStatus.currentBranch ?? "HEAD") onto") {
                ForEach(otherBranches.prefix(40), id: \.name) { branch in
                    Button(branch.name) { gitStatus.rebase(onto: branch.name) }
                }
            }
        } label: {
            Label("Merge", systemImage: "arrow.triangle.merge")
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(gitStatus.currentBranch == nil || otherBranches.isEmpty || gitStatus.isBusy)
        .help("Merge or rebase another branch into this one")
    }

    @ViewBuilder
    private var progress: some View {
        if gitStatus.isNetworkBusy {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                if let fraction = gitStatus.networkProgress?.fraction {
                    ProgressView(value: fraction).frame(width: 80)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(gitStatus.networkProgress?.phase ?? "Working…")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                Button("Cancel") { gitStatus.cancelNetworkActions() }
            }
        }
    }

    private func action(
        _ symbol: String, _ title: String, badge: String? = nil, enabled: Bool = true, _ run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text(title)
                if let badge { Text(badge).foregroundStyle(IDEAppearance.ColorToken.accent) }
            }
        }
        .disabled(!enabled)
        .accessibilityLabel(title)
    }
}
