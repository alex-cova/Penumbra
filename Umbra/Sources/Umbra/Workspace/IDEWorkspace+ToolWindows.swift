import Penumbra
import Foundation

/// The window's side of Go to Tool Window: one entry per tool window that exists right now.
extension IDEWorkspace {
    /// The tool windows that exist right now, for Go to Tool Window. Choosing one opens it (never
    /// toggles it shut), so the list can be used to jump between windows.
    func toolWindowEntries() -> [ToolWindowEntry] {
    // swiftlint:disable:previous cyclomatic_complexity function_body_length
        var entries: [ToolWindowEntry] = []
        func add(_ id: String, _ title: String, _ action: @escaping @MainActor @Sendable () -> Void) {
            entries.append(ToolWindowEntry(id: id, title: title, action: action))
        }
        add("explorer", "Project Explorer") { [weak self] in self?.sidebar.showAndFocusSidebarTab(.explorer) }
        add("structure", "Structure") { [weak self] in self?.sidebar.showAndFocusSidebarTab(.structure) }
        if bottomTabs.isAvailable(.sourceControl) {
            add("changes", "Changes") { [weak self] in self?.sidebar.showAndFocusSidebarTab(.changes) }
        }
        add("breakpoints", "Breakpoints") { [weak self] in self?.sidebar.showAndFocusSidebarTab(.breakpoints) }
        if let system = projectSystems.active {
            add(system.id, system.displayName) { [weak self] in
                guard let self, !self.sidebar.isProjectSidebarVisible else {
                    return
                }
                self.sidebar.toggleProjectSidebar()
            }
        }
        add("terminal", "Terminal") { [weak self] in
            guard let self, !self.bottomTabs.isToolWindowOpen(.terminal) else {
                return
            }
            self.bottomTabs.toggleToolWindow(.terminal)
        }
        if bottomTabs.isAvailable(.problems) {
            add("problems", "Problems") { [weak self] in self?.bottomTabs.show(.problems) }
        }
        if bottomTabs.isAvailable(.sourceControl) {
            add("sourceControl", "Git History") { [weak self] in self?.bottomTabs.show(.sourceControl) }
        }
        if bottomTabs.isAvailable(.debug) {
            add("debug", "Debug") { [weak self] in self?.bottomTabs.show(.debug) }
        }
        if bottomTabs.isAvailable(.usages) {
            add("usages", "Usages") { [weak self] in self?.bottomTabs.show(.usages) }
        }
        if bottomTabs.isAvailable(.typeHierarchy) {
            add("typeHierarchy", "Type Hierarchy") { [weak self] in self?.bottomTabs.show(.typeHierarchy) }
        }
        if bottomTabs.isAvailable(.callHierarchy) {
            add("callHierarchy", "Call Hierarchy") { [weak self] in self?.bottomTabs.show(.callHierarchy) }
        }
        if bottomTabs.isAvailable(.testResults) {
            add("testResults", "Test Results") { [weak self] in self?.bottomTabs.show(.testResults) }
        }
        if bottomTabs.isAvailable(.run) {
            add("run", "Run Output") { [weak self] in self?.bottomTabs.show(.run) }
        }
        if bottomTabs.isAvailable(.gradle) {
            add("gradleConsole", "Gradle Output") { [weak self] in self?.bottomTabs.show(.gradle) }
        }
        if bottomTabs.isAvailable(.maven) {
            add("mavenConsole", "Maven Output") { [weak self] in self?.bottomTabs.show(.maven) }
        }
        if bottomTabs.isAvailable(.http) {
            add("http", "HTTP Response") { [weak self] in self?.bottomTabs.show(.http) }
        }
        return entries
    }
}
