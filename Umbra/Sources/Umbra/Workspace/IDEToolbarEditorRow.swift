import SwiftUI

/// The titlebar row in editor mode: panel toggles, project title, document and global actions.
/// Extracted from `IDEToolbarPanel`.
struct IDEToolbarEditorRow: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                IDETitlebarPanelToggles(
                    hasContent: workspace.hasOpenProject || workspace.hasOpenDocuments,
                    isLeftPanelOpen: workspace.sidebar.showsSidebar,
                    isBottomPanelOpen: workspace.bottomPanel.isVisible,
                    hasRightPanel: workspace.projectSystems.active != nil,
                    isRightPanelOpen: workspace.sidebar.showsProjectSidebar,
                    toggleLeftPanel: workspace.sidebar.toggleSidebar,
                    toggleBottomPanel: workspace.terminal.toggleTerminal,
                    toggleRightPanel: workspace.sidebar.toggleProjectSidebar
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            IDETitlebarProjectTitle(
                title: workspace.project.rootURL?.lastPathComponent ?? "Umbra",
                branch: workspace.gitStatus.currentBranch,
                ahead: workspace.gitStatus.sync?.ahead ?? 0,
                behind: workspace.gitStatus.sync?.behind ?? 0,
                operation: workspace.gitStatus.operationPresentation?.badge,
                showSourceControl: workspace.showSourceControl
            )
            .fixedSize()

            HStack(spacing: IDEAppearance.Spacing.xxs) {
                IDEToolbarActionCluster(
                    showsCloseGroup: workspace.tabs.hasMultiplePanes,
                    items: workspace.toolbarItems(),
                    closeActivePane: workspace.tabs.closeActivePane
                )

                IDETitlebarGlobalActions(
                    showsGoToFile: workspace.hasOpenProject || workspace.hasOpenDocuments,
                    notificationSymbol: workspace.notifications.bellSymbol,
                    unseenNotifications: workspace.notifications.unseenCount,
                    isNotificationsOpen: workspace.notifications.isPanelPresented,
                    showQuickOpen: workspace.palette.showQuickOpen,
                    showCommandPalette: workspace.palette.showCommandPalette,
                    toggleNotifications: workspace.notifications.togglePanel
                )
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.leading, IDEAppearance.Spacing.trafficLightsInset)
        .padding(.trailing, IDEAppearance.Spacing.sm)
        .frame(maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        // No fill: the row sits over the traffic lights (SwiftUI's hosting view is above the
        // titlebar), so the frame color comes from `NSWindow.backgroundColor` underneath.
        .focusable(false)
        // Titlebar glyphs and targets; panel buttons keep the shared default size.
        .ideIconButtonSize(.titlebar)
    }
}
