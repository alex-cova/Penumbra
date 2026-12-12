import Foundation
import JavaIntelligence

/// The window as `IDEJavaRunProvider` sees it: the project, the stores, the tabs and the sheets it
/// owns. Mostly names the window already had; the rest are the window's answers to a provider that
/// must not know how the window is built.
extension IDEWorkspace: IDEJavaRunHost {
    var projectRootURL: URL? { project.rootURL }
    var runSessions: IDERunSessions { runs }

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
        runConfigurationDraft = configuration
    }

    func promptForGradleRunTask(_ prompt: IDEGradleRunTaskPrompt) {
        gradleRunTaskPrompt = prompt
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

    /// Debug the last run configuration, else the active file's (Run ▸ Debug).
    func debugLastConfiguration() {
        guard var configuration = lastRunConfiguration ?? javaRun.activeRunConfiguration() else { return }
        configuration.launchMode = .debug
        javaRun.debugLaunch(configuration)
    }

    /// Rerun in the Debug tool window: the last debugged tests, else the last configuration.
    func rerunDebugSession() {
        if testResults.lastRunWasDebug, testResults.lastScope != nil {
            rerunTests(failedOnly: false, debug: true)
        } else {
            debugLastConfiguration()
        }
    }
}
