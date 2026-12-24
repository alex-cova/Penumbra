import SwiftUI

/// The Git workspace: the window's whole content while `IDEWorkspace.mode.current == .git`. A toolbar over
/// three cards (ref sidebar, the destination's content, the inspector) and a status line, with the editor
/// mounted and hidden underneath so leaving finds it as it was. Layout follows `docs/git-improvement-plan.md` §2.
struct IDEGitWorkspaceView: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitWorkspaceView")
        VStack(spacing: 0) {
            if controller.hasRepository {
                IDEGitWorkspaceToolbar()
                panes
                IDEGitWorkspaceStatusBar()
            } else {
                emptyState
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        // Text that names no colour of its own takes the theme's, not the window appearance's.
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        // No window status bar in this mode, so the cards need their own gap at the bottom.
        .padding(.bottom, IDEAppearance.Spacing.panelGap)
        .onAppear { controller.didShow() }
        // Tags, remotes, stashes and worktrees are read on demand, so a ref change reads them again.
        .onChange(of: workspace.gitStatus.refsGeneration) { _, _ in controller.reloadRefLists() }
    }

    /// The saved widths are applied after the first frame (the layout is read in `didShow`), so the splits are
    /// rebuilt once it has loaded: a split resolves its ideal size only when it first appears.
    private var panes: some View {
        let gap = IDEAppearance.Spacing.panelGap
        return SplitPanes(
            minPrimary: 180, maxPrimary: 420, idealPrimary: controller.sidebarWidth, minSecondary: 480,
            priority: .primary,
            hiddenSide: controller.showsSidebar ? nil : .primary,
            onResize: { primary, _ in controller.sidebarWidth = primary }
        ) {
            IDEGitWorkspaceSidebar()
                .idePanel()
                .padding(.leading, gap)
        } secondary: {
            SplitPanes(
                minPrimary: 360, minSecondary: 300, maxSecondary: 720, idealSecondary: controller.inspectorWidth,
                priority: .secondary,
                hiddenSide: showsInspector ? nil : .secondary,
                onResize: { _, secondary in controller.inspectorWidth = secondary }
            ) {
                center
                    .idePanel()
                    .padding(.horizontal, gap)
            } secondary: {
                inspector
                    .idePanel()
                    .padding(.trailing, gap)
            }
        }
        .id(controller.layoutLoadCount)
    }

    /// The inspector shows a commit (History) or the selected file's diff (Changes); the other
    /// destinations have nothing for it.
    private var showsInspector: Bool {
        controller.showsInspector && (controller.destination == .history || controller.destination == .changes || controller.destination == .stashes)
    }

    @ViewBuilder
    private var inspector: some View {
        if controller.destination == .changes {
            IDEGitStagingDiffInspector()
        } else if controller.destination == .stashes {
            IDEGitStashDiffInspector()
        } else {
            IDEGitCommitInspector()
        }
    }

    @ViewBuilder
    private var center: some View {
        switch controller.destination {
        case .history:
            IDEGitHistoryView()
        case .changes:
            IDEGitStagingView()
        case .stashes:
            IDEGitStashPanel(gitStatus: workspace.gitStatus)
        case .worktrees:
            IDEGitWorktreesView()
        case .undoHistory:
            IDEGitUndoHistoryView()
        case .submodules:
            IDEGitSubmodulesView()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "circle.hexagongrid")
                .font(.system(size: 28))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text("This window has no Git repository. Open one, or choose Git ▸ Create Git Repository.")
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Button("Back to Editor") { controller.leave() }
                .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
