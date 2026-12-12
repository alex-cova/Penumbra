import Foundation
import JavaIntelligence

/// The window as `IDEJavaRunProvider` sees it: the project, the stores, the tabs and the sheets it
/// owns. Mostly names the window already had; the rest are the window's answers to a provider that
/// must not know how the window is built.
extension IDEWorkspace: IDEJavaRunHost {
    var projectRootURL: URL? { project.rootURL }
    var runSessions: IDERunSessions { runs }
    var runConfigurations: [JavaRunConfiguration] { run.runConfigurations }

    func refreshLastRunConfiguration() {
        run.refreshLastRunConfiguration()
    }

    func showRunTab() {
        bottomTabs.show(.run)
    }

    func showGradleConsole() {
        showGradleOutput()
    }

    func showMavenConsole() {
        showMavenOutput()
    }

    func openRunConfigurationDraft(_ configuration: JavaRunConfiguration) {
        run.runConfigurationDraft = configuration
    }

    func promptForGradleRunTask(_ prompt: IDEGradleRunTaskPrompt) {
        run.gradleRunTaskPrompt = prompt
    }

    func showCoverageTabIfWanted() {
        if IDEPreferences.shared.javaCoverageOpensWindow { showCoverageTab() }
    }

    func reportInstrumentationNote(_ message: String) {
        if javaSupport.maven.isActive, !javaSupport.gradle.isActive {
            maven.appendConsoleNote(message)
        } else {
            gradle.appendConsoleNote(message)
        }
    }

    // MARK: - Debug launches

    /// Rerun in the Debug tool window: the last debugged tests, else the last configuration.
    func rerunDebugSession() {
        if testResults.lastRunWasDebug, testResults.lastScope != nil {
            rerunTests(failedOnly: false, debug: true)
        } else {
            run.debugLastConfiguration()
        }
    }
}
