import Foundation

/// The window's side of `IDEBottomPanelController` (and the one tab-showing call the terminal
/// controller asks of its window).
extension IDEWorkspace: IDEBottomPanelHost {
    func refreshGitStatus() {
        gitStatus.refresh()
    }

    /// Whether `tab` has something to show now. Each read-only tab appears with its own content: Run
    /// with the first program Run starts, a hierarchy once one was requested (or pinned), Debug with a
    /// session that was not dismissed, Gradle and Maven while a sync or goal runs or has output worth
    /// revisiting, HTTP for an `.http` file or after a request, Problems and Usages with a project
    /// and a search. Source control waits for git's first status. Docker always has one; a language
    /// module's own tab is there while the module offers it.
    func isBottomTabAvailable(_ tab: IDEBottomPanelTab) -> Bool {
        switch tab {
        case .docker: true
        case .problems: hasOpenProject
        case .usages: usages.hasContent
        case .sourceControl: gitStatus.isChromeVisible
        case .run: runs.hasContent
        case .typeHierarchy: hierarchies.typeHierarchy.hasContent || !hierarchies.typePins.isEmpty
        case .callHierarchy: hierarchies.callHierarchy.hasContent || !hierarchies.callPins.isEmpty
        case .debug: debugger.presentsDebugger
        case .testResults: testResults.hasContent || gradle.isActive
        case .gradle: gradle.showsConsole
        case .maven: maven.showsConsole
        case .http: statusLanguage == "http" || httpSupport.isSending || !httpSupport.responseLog.lines.isEmpty
        default: languageModuleBottomTabs().contains { $0.tab == tab }
        }
    }

    /// What `IDETerminalHost` asks: show a read-only tab and reveal the panel.
    func showBottomTab(_ tab: IDEBottomPanelTab) {
        bottomTabs.show(tab)
    }

    func showAndFocusBottomTab(_ tab: IDEBottomPanelTab) {
        bottomTabs.showAndFocus(tab)
    }

    // MARK: - Closing tabs that are window state

    func closeUsages() {
        usages.clear()
        bottomTabs.deselect(.usages)
    }

    func closeTestResults() {
        if !gradle.isActive { testResults.clear() }
        bottomTabs.deselect(.testResults)
    }

    /// What `IDETerminalHost` asks: whether Changes and History appear.
    var showsSourceControlTab: Bool { isBottomTabAvailable(.sourceControl) }
}
