import Foundation

/// Build Project from the Run toolbar, and telling the user why something did not start. Run and
/// Debug themselves are `IDERunController` (`workspace.run`).
extension IDEWorkspace {
    public func buildGradleProject() {
        guard let system = projectSystems.active, project.rootURL != nil else { return }
        if let tab = system.consoleTab {
            bottomTabs.show(tab)
        }
        system.build()
    }

    /// `IDEProblemReporting`: a line in the build console of the project's build tool.
    func reportRunProblem(_ message: String) {
        if javaSupport.maven.isActive, !javaSupport.gradle.isActive {
            maven.appendConsoleNote(message)
            showMavenOutput()
        } else {
            gradle.appendConsoleNote(message)
            showGradleOutput()
        }
    }
}
