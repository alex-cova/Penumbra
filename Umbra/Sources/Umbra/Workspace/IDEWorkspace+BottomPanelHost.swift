import Foundation

/// The window's side of `IDEBottomPanelController` (and the one tab-showing call the terminal
/// controller asks of its window).
extension IDEWorkspace: IDEBottomPanelHost {
    func refreshGitStatus() {
        gitStatus.refresh()
    }

    /// Whether `tab` has something to show now. Docker always does; a language module's tab is
    /// there while the module offers it.
    func isBottomTabAvailable(_ tab: IDEBottomPanelTab) -> Bool {
        if tab == .docker {
            return true
        }
        if tab == .problems {
            return showsProblemsTab
        }
        if tab == .debug {
            return showsDebugTab
        }
        if tab == .usages {
            return showsUsagesTab
        }
        if tab == .sourceControl {
            return showsSourceControlTab
        }
        return languageModuleBottomTabs().contains { $0.tab == tab }
    }

    /// What `IDETerminalHost` asks: show a read-only tab and reveal the panel.
    func showBottomTab(_ tab: IDEBottomPanelTab) {
        bottomTabs.show(tab)
    }
}
