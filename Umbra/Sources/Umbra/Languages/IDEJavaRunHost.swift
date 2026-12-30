import EditorIntelligence
import Foundation
import JavaIntelligence

/// What the Java run provider asks of its window. The window conforms (`IDEWorkspace`), and the
/// provider holds it weakly, so Run never keeps a window alive. Everything the provider shows or
/// stores goes through here: the window owns the tabs, the stores and the sheets.
@MainActor
protocol IDEJavaRunHost: IDEProjectRoot, IDEProblemReporting {
    /// The file Run and Debug apply to: the active editor's file, as of the last availability refresh.
    var runFileURL: URL? { get }
    var runConfigurationStore: JavaRunConfigurationCatalog { get }
    /// Every run configuration of the project, as the toolbar picker lists them.
    var runConfigurations: [JavaRunConfiguration] { get }
    var runSessions: IDERunSessions { get }
    var testResults: IDETestResultsStore { get }
    var problems: IDEProblemsStore { get }
    var notifications: IDENotificationCenter { get }
    /// The test class of the active file, kept by the gutter refresh.
    var activeJavaTestClass: JavaTestClass? { get }
    /// What the last run with coverage measured.
    var coverage: IDECoverageController { get }

    /// The text of `url` if it is open, unsaved edits included.
    func openBufferText(for url: URL) -> String?
    /// A build finished: adopts its per-file diagnostics for the open editors (squiggles and the
    /// error stripe, not just the Problems list) and repaints the panes showing them. `texts` is
    /// the text each file's diagnostics were mapped against, keyed by file.
    func noteBuildDiagnostics(_ diagnostics: [URL: [Diagnostic]], source: String, texts: [URL: String])
    /// Re-reads the project's configurations and the last one into the picker.
    func refreshLastRunConfiguration()
    /// Whether `root` may run the configurations it ships.
    func isRunTrusted(_ root: URL) -> Bool
    /// Asks whether `root` may run its own configurations, unless it already may.
    func confirmRunTrust(for root: URL) async -> Bool
    func showRunTab()
    func showGradleConsole()
    func showMavenConsole()
    func showTestResults()
    func showProblems()
    /// Opens Edit Configurations on `configuration` (a new entry if it is not saved yet).
    func openRunConfigurationDraft(_ configuration: JavaRunConfiguration)
    func promptForGradleRunTask(_ prompt: IDEGradleRunTaskPrompt)
    /// The window's debugger: a launch attaches its sessions and reads the breakpoints.
    var debugger: IDEDebuggerController { get }
    func showDebugTab()
    /// Runs `action` once unsaved buffers are written (at once when there are none): a program starts from disk.
    func afterSavingUnsaved(_ action: @escaping @MainActor () -> Void)
    /// Opens the Coverage tab when Settings asks for it.
    func showCoverageTabIfWanted()
    /// Repaints the coverage bands of every open editor.
    func refreshCoverageBands()
    /// Says something about an instrumented Gradle run where the user will see it (the Gradle console).
    func reportInstrumentationNote(_ message: String)
    /// Opens `recordings` (Flight Recorder files of one run) in the profiler.
    func openProfile(recordings: [URL], title: String, runID: String?, project: URL?)
    /// Opens the profiler on a run that has just started, showing live charts until it ends.
    /// `processID` is the program's pid when the run is a process Umbra started itself.
    func beginLiveProfile(
        title: String, runID: String, snapshotDirectory: URL, jcmd: URL?, jps: URL?,
        processID: (@MainActor () -> Int32?)?
    )
    /// Whether the run has a profiler tab waiting for its recording.
    func hasLiveProfile(runID: String) -> Bool
    /// The run ended without a recording: that tab says why.
    func endLiveProfile(runID: String, failure: String)
}
