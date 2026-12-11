import Foundation

/// The window's side of `IDESidebarController`: what its tabs depend on.
extension IDEWorkspace: IDESidebarHost {
    var hasProjectSidebarContent: Bool { projectSystems.active != nil }

    func sidebarTabWillShow(_ tab: IDESidebarTab) {
        IDESidebarTabs.descriptor(for: tab)?.onShow(self)
    }

    func saveSession() {
        persistence.save()
    }
}
