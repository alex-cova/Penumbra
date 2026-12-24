import Foundation
import Observation
import SwiftUI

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
    /// module, is shown this way. The keyboard stays where it is: a click on the tab strip and output
    /// that brings its own tab forward both come here, and neither may interrupt typing.
    func show(_ tab: IDEBottomPanelTab) {
        if tab == .problems, host?.isBottomTabAvailable(.problems) != true {
            return
        }
        if bottomPanel.isVisible {
            bottomPanel.selectedTab = tab
        } else {
            // Animating the reveal separately from selection can leave the editor at full
            // height while the toolbar already shows the panel as open.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                bottomPanel.selectedTab = tab
                bottomPanel.isVisible = true
            }
            host?.saveSession()
        }
        if tab == .sourceControl {
            host?.refreshGitStatus()
        }
        // A request for a tab that is no longer in front must not be answered later.
        if bottomPanel.pendingFocusTab != tab {
            bottomPanel.cancelFocusRequest()
        }
    }

    /// Shows `tab` and moves the keyboard into it: a shortcut, a menu command, Go to Tool Window.
    /// Never hides it, so it also returns the keyboard to a tab that is already showing.
    func showAndFocus(_ tab: IDEBottomPanelTab) {
        guard tab == .terminal else {
            show(tab)
            if isToolWindowOpen(tab) { bottomPanel.requestFocus() }
            return
        }
        bottomPanel.selectedTab = .terminal
        if let id = bottomPanel.selectedTabID ?? bottomPanel.tabs.first?.id {
            terminal.selectTerminalTab(id)
            revealPanel()
        } else {
            terminal.addTerminalTab()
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
    /// panel, clicking any other one shows the panel on that tab, with the keyboard in it.
    func toggleToolWindow(_ tab: IDEBottomPanelTab) {
        if isToolWindowOpen(tab) {
            terminal.hideTerminal()
        } else {
            showAndFocus(tab)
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
