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

    func isRunTrusted(_ root: URL) -> Bool {
        runTrust.isTrusted(root)
    }

    func confirmRunTrust(for root: URL) async -> Bool {
        let gate = IDEProjectTrustGate(store: runTrust) { [weak self] url in
            await self?.promptProjectTrust(
                message: "Trust and run configurations from “\(url.lastPathComponent)”?",
                detail: "This run configuration is stored in the project (.umbra/runConfigurations). Its VM options, "
                    + "environment and JDK can run any program. Trust this folder only if you trust its contents."
            ) ?? false
        }
        return await gate.confirmTrust(for: root)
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
