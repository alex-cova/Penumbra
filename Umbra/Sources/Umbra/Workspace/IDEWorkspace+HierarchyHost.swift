import Foundation

/// The window as `IDEHierarchyController` sees it. Window glue only; the hierarchy logic is in
/// `Panels/IDEHierarchyController.swift`.
extension IDEWorkspace: IDEHierarchyHost {
    var activeLanguageIdentifier: String? { workbench.activePane.selectedDocument?.languageIdentifier }

    func deselectBottomTab(_ tab: IDEBottomPanelTab) {
        bottomTabs.deselect(tab)
    }
}
