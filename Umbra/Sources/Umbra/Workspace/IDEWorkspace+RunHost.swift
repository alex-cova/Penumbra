import Foundation

/// The window as `IDERunController` sees it. Window glue only; Run's configurations and actions are
/// in `Run/IDERunController.swift`.
extension IDEWorkspace: IDERunControllerHost {
    var javaLaunching: any IDEJavaLaunching { javaRun }

    func isBottomTabSelected(_ tab: IDEBottomPanelTab) -> Bool {
        bottomTabs.isSelected(tab)
    }
}
