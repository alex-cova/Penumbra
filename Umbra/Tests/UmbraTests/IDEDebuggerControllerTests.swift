import AppKit
import XCTest
@testable import Umbra

/// The debugger controller against a fake host: no window, no editor.
@MainActor
final class IDEDebuggerControllerTests: XCTestCase {

    @MainActor
    private final class FakeHost: IDEDebuggerHost {
        var projectRootURL: URL?
        var window: NSWindow? { nil }
        let alertPresenter: any IDEAlertPresenting = IDESystemAlertPresenter()
        var activeEditor: IDEDebuggerEditor? { nil }
        var visibleEditors: [IDEDebuggerEditor] { [] }
        var debugTabShown = 0
        var gradleCancelled = 0
        var mavenCancelled = 0
        var problems: [String] = []
        var gutterRefreshes = 0
        var revealed: [(URL, Int)] = []

        init(root: URL?) { projectRootURL = root }

        func openBufferText(for url: URL) -> String? { nil }
        func showDebugTab() { debugTabShown += 1 }
        func reportRunProblem(_ message: String) { problems.append(message) }
        func revealDebugStop(file: URL, line: Int, selectsLine: Bool) { revealed.append((file, line)) }
        func refreshExecutionLineBackgrounds() {}
        func showEditorHint(_ text: String) {}
        func cancelGradleTasks() { gradleCancelled += 1 }
        func cancelMavenTasks() { mavenCancelled += 1 }
        func refreshBreakpointGutters() { gutterRefreshes += 1 }
    }

    private var root: URL!
    private var host: FakeHost!
    private var controller: IDEDebuggerController!
    private var store: JavaBreakpointStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("debugger-controller-\(UUID().uuidString)")
        host = FakeHost(root: root)
        store = JavaBreakpointStore(storeURL: root.appendingPathComponent("breakpoints.json"))
        controller = IDEDebuggerController(breakpointStore: store)
        controller.attach(host: host)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "umbra.debug.watches." + root.standardizedFileURL.path)
    }

    func testStartsIdleWithNoDebuggerShown() {
        XCTAssertFalse(controller.presentsDebugger)
        XCTAssertFalse(controller.isStopped)
        XCTAssertFalse(controller.isRunning)
        XCTAssertFalse(controller.dapIsCurrent)
    }

    func testWatchesPersistPerProjectAndReachTheJavaSession() {
        controller.addWatch("  count + 1 ")
        controller.addWatch("count + 1")
        controller.addWatch("name")
        XCTAssertEqual(controller.watches, ["count + 1", "name"])
        XCTAssertEqual(controller.java.watches, ["count + 1", "name"])
        XCTAssertEqual(host.debugTabShown, 2, "a duplicate does not open the tab again")

        let reopened = IDEDebuggerController(breakpointStore: store)
        reopened.attach(host: host)
        reopened.loadWatches()
        XCTAssertEqual(reopened.watches, ["count + 1", "name"])

        controller.replaceWatch("name", with: "")
        controller.removeWatch("count + 1")
        XCTAssertTrue(controller.watches.isEmpty)
        XCTAssertTrue(controller.java.watches.isEmpty)
    }

    func testWatchesOfAnotherProjectAreNotLoaded() {
        controller.addWatch("x")
        let other = FakeHost(root: root.appendingPathComponent("other"))
        let elsewhere = IDEDebuggerController(breakpointStore: store)
        elsewhere.attach(host: other)
        elsewhere.loadWatches()
        XCTAssertTrue(elsewhere.watches.isEmpty)
    }

    func testSwiftSessionIsTheCurrentOneWhileItIsActive() {
        controller.dap.state = .running
        XCTAssertTrue(controller.dapIsCurrent)
        XCTAssertTrue(controller.isRunning)
        XCTAssertTrue(controller.presentsDebugger)
    }

    func testStopCancelsTheGradleRunAndClearsWhatItHeld() {
        controller.gradleDebugActive = true
        controller.stop()
        XCTAssertFalse(controller.gradleDebugActive)
        XCTAssertNil(controller.debugRunSession)
        XCTAssertEqual(host.gradleCancelled, 1)
        XCTAssertEqual(host.mavenCancelled, 0)
    }

    func testStopLeavesBuildToolsAloneForAPlainSession() {
        controller.stop()
        XCTAssertEqual(host.gradleCancelled, 0)
        XCTAssertEqual(host.mavenCancelled, 0)
    }

    func testResetForClosedProjectGoesBackToIdle() {
        controller.gradleDebugActive = true
        controller.resetForClosedProject()
        XCTAssertFalse(controller.gradleDebugActive)
        XCTAssertFalse(controller.presentsDebugger)
    }

    func testNoExecutionLineWhileNothingIsStopped() {
        XCTAssertTrue(controller.executionLineBackgrounds(forFile: root.appendingPathComponent("Main.java")).isEmpty)
    }

    // MARK: - Breakpoints

    private var main: URL { root.appendingPathComponent("Main.java") }

    func testToggleMirrorsTheStoreAndSurvivesARefresh() {
        controller.toggleBreakpoint(atLine: 4, file: main)
        XCTAssertEqual(controller.breakpoints.map(\.line), [4])
        XCTAssertEqual(controller.lineBreakpoint(at: 4, file: main)?.line, 4)
        controller.toggleBreakpoint(atLine: 4, file: main)
        XCTAssertTrue(controller.breakpoints.isEmpty)
    }

    func testChangesRefreshTheGuttersAndSelectTheAddedBreakpoint() {
        let breakpoint = JavaBreakpoint(filePath: main.path, line: 7)
        controller.addBreakpoint(breakpoint)
        XCTAssertEqual(controller.selectedBreakpointID, breakpoint.id)
        XCTAssertEqual(host.gutterRefreshes, 1)
        controller.setBreakpointEnabled(breakpoint, enabled: false)
        XCTAssertEqual(controller.breakpoints.first?.isEnabled, false)
        controller.removeBreakpoint(breakpoint)
        XCTAssertTrue(controller.breakpoints.isEmpty)
        XCTAssertEqual(host.gutterRefreshes, 3)
    }

    func testMutingHidesLineBreakpointsFromTheDebugAdapter() {
        controller.addBreakpoint(JavaBreakpoint(filePath: main.path, line: 2))
        controller.addBreakpoint(JavaBreakpoint(filePath: main.path, line: 9, isEnabled: false))
        XCTAssertEqual(controller.enabledLineBreakpointsByPath(), [main.path: [2]])
        controller.toggleBreakpointsMuted()
        XCTAssertTrue(controller.breakpointsMuted)
        XCTAssertTrue(controller.enabledLineBreakpointsByPath().isEmpty)
        controller.setBreakpointsMuted(false)
        XCTAssertFalse(controller.breakpointsMuted)
    }

    func testRemoveAllAndBreakpointsOfAnotherProject() {
        controller.addBreakpoint(JavaBreakpoint(filePath: main.path, line: 1))
        let other = FakeHost(root: root.appendingPathComponent("other"))
        let elsewhere = IDEDebuggerController(breakpointStore: store)
        elsewhere.attach(host: other)
        elsewhere.refreshBreakpoints()
        XCTAssertTrue(elsewhere.breakpoints.isEmpty)
        controller.removeAllBreakpoints()
        XCTAssertTrue(controller.breakpoints.isEmpty)
    }

    func testMovedLinesAndDeletedLinesFollowEdits() {
        let kept = JavaBreakpoint(filePath: main.path, line: 3)
        let gone = JavaBreakpoint(filePath: main.path, line: 8)
        controller.addBreakpoint(kept)
        controller.addBreakpoint(gone)
        controller.moveBreakpointLines(in: main, to: [kept.id: 5], removing: [gone.id])
        XCTAssertEqual(controller.breakpoints.map(\.line), [5])
    }

    func testOpeningABreakpointRevealsItsLine() {
        controller.openBreakpoint(JavaBreakpoint(filePath: main.path, line: 6))
        XCTAssertEqual(host.revealed.first?.1, 6)
    }

    func testRunToCursorDoesNothingUnlessStopped() {
        controller.runToCursor(file: root.appendingPathComponent("Main.java"), line: 3, force: false)
        XCTAssertTrue(host.problems.isEmpty)
    }

    func testEvaluateOnlyOpensTheTabWhileStopped() {
        controller.showEvaluateExpression(prefill: "x")
        XCTAssertEqual(host.debugTabShown, 0)
    }
}
