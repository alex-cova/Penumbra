import Foundation
import Observation

/// What the bottom-tabs controller asks of its window.
@MainActor
protocol IDEBottomPanelHost: AnyObject {
    func saveSession()
    func refreshGitStatus()
    /// Whether a read-only tab has something to show now (Problems, Debug, Usages, Source Control,
    /// a language module's own tab). The window knows the features; the controller does not.
    func isBottomTabAvailable(_ tab: IDEBottomPanelTab) -> Bool
}

/// Which tab the bottom panel shows: selecting and revealing the read-only tabs (Problems, Run,
/// Usages, Debug, a language's own), the tool-window stripe's toggle, and falling back to a shell
/// when a tab goes away. Owned by `IDEWorkspace` as `bottomTabs` over the window's
/// `IDEBottomPanelModel`; the shells themselves are `IDETerminalController`.
@MainActor
@Observable
final class IDEBottomPanelController {
    @ObservationIgnored private let bottomPanel: IDEBottomPanelModel
    @ObservationIgnored private let terminal: IDETerminalController
    @ObservationIgnored private weak var host: (any IDEBottomPanelHost)?

    init(bottomPanel: IDEBottomPanelModel, terminal: IDETerminalController) {
        self.bottomPanel = bottomPanel
        self.terminal = terminal
    }

    func attach(host: any IDEBottomPanelHost) {
        self.host = host
    }

    /// Whether `tab` has something to show now (the stripe, the strip and the palette ask this).
    func isAvailable(_ tab: IDEBottomPanelTab) -> Bool {
        host?.isBottomTabAvailable(tab) ?? false
    }

    /// Whether `tab` is the bottom panel's selected tab (the stripe and the strip read this).
    func isSelected(_ tab: IDEBottomPanelTab) -> Bool {
        bottomPanel.selectedTab == tab
    }

    /// Selects `tab` and reveals the bottom panel. Every tab, built in or contributed by a language
    /// module, is shown this way.
    func show(_ tab: IDEBottomPanelTab) {
        if tab == .problems, host?.isBottomTabAvailable(.problems) != true {
            return
        }
        bottomPanel.selectedTab = tab
        revealPanel()
        if tab == .sourceControl {
            host?.refreshGitStatus()
        }
    }

    /// Takes `tab` out of the selection (it closed): back to the shell if it was the selected one.
    func deselect(_ tab: IDEBottomPanelTab) {
        if bottomPanel.selectedTab == tab {
            bottomPanel.selectedTab = .terminal
        }
    }

    /// Whether a tool-window stripe button for `tab` should read as open: the bottom panel is
    /// showing and that tab is the selected one.
    func isToolWindowOpen(_ tab: IDEBottomPanelTab) -> Bool {
        bottomPanel.isVisible && bottomPanel.selectedTab == tab
    }

    /// Tool-window stripe behavior (IntelliJ): clicking the open tab's button hides the bottom
    /// panel, clicking any other one shows the panel on that tab.
    func toggleToolWindow(_ tab: IDEBottomPanelTab) {
        if isToolWindowOpen(tab) {
            terminal.hideTerminal()
            return
        }
        switch tab {
        case .terminal:
            bottomPanel.selectedTab = .terminal
            if let id = bottomPanel.selectedTabID ?? bottomPanel.tabs.first?.id {
                terminal.selectTerminalTab(id)
                revealPanel()
            } else {
                terminal.addTerminalTab()
            }
        case .sourceControl:
            show(.sourceControl)
        default:
            bottomPanel.selectedTab = tab
            revealPanel()
        }
    }

    /// The project went away: its Run and Coverage tabs close, and a tab that has nothing to show
    /// any more gives way to the shell, so a later Untitled file does not show a blank page.
    func fallBackFromUnavailableTabs() {
        deselect(.run)
        deselect(.coverage)
        if bottomPanel.selectedTab != .terminal, host?.isBottomTabAvailable(bottomPanel.selectedTab) != true {
            bottomPanel.selectedTab = .terminal
        }
    }

    private func revealPanel() {
        guard !bottomPanel.isVisible else { return }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { bottomPanel.isVisible = true }
        host?.saveSession()
    }
}
