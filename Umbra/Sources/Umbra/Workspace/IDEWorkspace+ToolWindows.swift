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
        add("explorer", "Project") { [weak self] in self?.sidebar.showAndFocusSidebarTab(.explorer) }
        add("structure", "Structure") { [weak self] in self?.sidebar.showAndFocusSidebarTab(.structure) }
        if showsSourceControlTab {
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
        if showsProblemsTab {
            add("problems", "Problems") { [weak self] in self?.bottomTabs.show(.problems) }
        }
        if showsSourceControlTab {
            add("sourceControl", "History") { [weak self] in self?.bottomTabs.show(.sourceControl) }
        }
        if showsDebugTab {
            add("debug", "Debug") { [weak self] in self?.bottomTabs.show(.debug) }
        }
        if showsUsagesTab {
            add("usages", "Usages") { [weak self] in self?.bottomTabs.show(.usages) }
        }
        if showsTypeHierarchyTab {
            add("typeHierarchy", "Type Hierarchy") { [weak self] in self?.bottomTabs.show(.typeHierarchy) }
        }
        if showsCallHierarchyTab {
            add("callHierarchy", "Call Hierarchy") { [weak self] in self?.bottomTabs.show(.callHierarchy) }
        }
        if showsTestResultsTab {
            add("testResults", "Test Results") { [weak self] in self?.bottomTabs.show(.testResults) }
        }
        if showsRunTab {
            add("run", "Run Output") { [weak self] in self?.bottomTabs.show(.run) }
        }
        if showsGradleConsoleTab {
            add("gradleConsole", "Gradle Output") { [weak self] in self?.bottomTabs.show(.gradle) }
        }
        if showsMavenConsoleTab {
            add("mavenConsole", "Maven Output") { [weak self] in self?.bottomTabs.show(.maven) }
        }
        if showsHTTPTab {
            add("http", "HTTP Response") { [weak self] in self?.bottomTabs.show(.http) }
        }
        return entries
    }
}
