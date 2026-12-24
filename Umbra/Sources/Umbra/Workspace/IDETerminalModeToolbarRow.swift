import SwiftUI

/// The titlebar row in Terminal mode: the folder's name at the leading end, the way to the other two
/// modes and the global actions at the trailing end. The bottom panel's own tab bar (new shell,
/// splits) sits in the terminal below it.
struct IDETerminalModeToolbarRow: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Text(workspace.project.rootURL?.lastPathComponent ?? "Terminal")
                .font(IDEAppearance.Typography.titlebarTitle)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: IDEAppearance.Spacing.xxs) {
                IDEIconButton(
                    systemImage: "bolt",
                    help: IDEMenuShortcuts.label("Command Palette", key: IDEMenuShortcuts.displayString(for: .commandPalette)),
                    action: workspace.palette.showCommandPalette
                )
                IDEIconButton(
                    systemImage: workspace.notifications.bellSymbol,
                    help: "Notifications",
                    tint: workspace.notifications.unseenCount > 0 && !workspace.notifications.isPanelPresented
                        ? IDEAppearance.ColorToken.accent : nil,
                    isActive: workspace.notifications.isPanelPresented,
                    badge: workspace.notifications.unseenCount,
                    action: workspace.notifications.togglePanel
                )
                IDEIconButton(
                    systemImage: IDEStartupMode.agentic.symbolName,
                    help: "AI Mode",
                    action: { workspace.mode.showAIMode(tab: .code) }
                )
                IDEIconButton(
                    systemImage: "curlybraces",
                    help: "Back to the Editor",
                    action: workspace.mode.showEditorMode
                )
                IDEIconButton(
                    systemImage: IDEStartupMode.terminal.symbolName,
                    help: "Terminal mode",
                    isActive: true,
                    action: {}
                )
                .allowsHitTesting(false)
                IDEIconButton(
                    systemImage: "gearshape",
                    help: "Settings",
                    action: workspace.showSettings
                )
            }
        }
        .padding(.leading, IDEAppearance.Spacing.trafficLightsInset)
        .padding(.trailing, IDEAppearance.Spacing.sm)
        .frame(maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .focusable(false)
        .ideIconButtonSize(.titlebar)
    }
}
