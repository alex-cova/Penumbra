import Foundation

/// The window as `IDERunController` sees it. Window glue only; Run's configurations and actions are
/// in `Run/IDERunController.swift`.
extension IDEWorkspace: IDERunControllerHost {
    var javaLaunching: any IDEJavaLaunching { javaRun }

    func refreshRunAvailability() {
        // Only an editor that exists: asking for the active one would build it.
        guard let textView = editorHosts.peek(workbench.activePaneID)?.textView else { return }
        refreshJavaRunAvailability(from: textView)
    }

    func isBottomTabSelected(_ tab: IDEBottomPanelTab) -> Bool {
        bottomTabs.isSelected(tab)
    }
}
