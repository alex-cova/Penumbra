import SwiftUI

/// The always-available actions at the trailing end of the titlebar.
struct IDETitlebarGlobalActions: View {
    let showsGoToFile: Bool
    let notificationSymbol: String
    let unseenNotifications: Int
    let isNotificationsOpen: Bool
    let showQuickOpen: () -> Void
    let showCommandPalette: () -> Void
    let toggleNotifications: () -> Void

    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xxs) {
            IDEIconButton(
                systemImage: "bolt",
                help: IDEMenuShortcuts.label("Command Palette", key: IDEMenuShortcuts.displayString(for: .commandPalette)),
                action: showCommandPalette
            )

            if showsGoToFile {
                IDEIconButton(
                    systemImage: "magnifyingglass",
                    help: "Go to File…",
                    action: showQuickOpen
                )
            }

            IDEIconButton(
                systemImage: notificationSymbol,
                help: "Notifications",
                tint: unseenNotifications > 0 && !isNotificationsOpen ? IDEAppearance.ColorToken.accent : nil,
                isActive: isNotificationsOpen,
                badge: unseenNotifications,
                action: toggleNotifications
            )

            IDEIconButton(
                systemImage: "brain",
                help: workspace.hasOpenProject ? "Agent" : "Open a folder to use the agent",
                isActive: workspace.agent.isPanelVisible && workspace.hasOpenProject,
                action: workspace.agentEntry.togglePanel
            )
            .disabled(!workspace.hasOpenProject)
            .accessibilityIdentifier(IDEACPAccessibility.agentToggle)

            IDEIconButton(
                systemImage: IDEStartupMode.agentic.symbolName,
                help: "AI Mode",
                action: { workspace.mode.showAIMode() }
            )

            IDEIconButton(
                systemImage: "gearshape",
                help: "Settings",
                action: workspace.showSettings
            )
            .accessibilityIdentifier(IDEACPAccessibility.settingsOpen)
        }
    }
}
