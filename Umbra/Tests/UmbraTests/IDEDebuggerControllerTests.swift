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
        var removedByHit: [UUID] = []

        init(root: URL?) { projectRootURL = root }

        func openBufferText(for url: URL) -> String? { nil }
        func showDebugTab() { debugTabShown += 1 }
        func reportRunProblem(_ message: String) { problems.append(message) }
        func revealDebugStop(file: URL, line: Int, selectsLine: Bool) {}
        func refreshExecutionLineBackgrounds() {}
        func showEditorHint(_ text: String) {}
        func cancelGradleTasks() { gradleCancelled += 1 }
        func cancelMavenTasks() { mavenCancelled += 1 }
        func debuggerRemovedBreakpointByHit(_ id: UUID) { removedByHit.append(id) }
        func debuggerBreakpointVerificationChanged() {}
    }

    private var root: URL!
    private var host: FakeHost!
    private var controller: IDEDebuggerController!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("debugger-controller-\(UUID().uuidString)")
        host = FakeHost(root: root)
        controller = IDEDebuggerController()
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

        let reopened = IDEDebuggerController()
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
        let elsewhere = IDEDebuggerController()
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

    func testRunToCursorDoesNothingUnlessStopped() {
        controller.runToCursor(file: root.appendingPathComponent("Main.java"), line: 3, force: false)
        XCTAssertTrue(host.problems.isEmpty)
    }

    func testEvaluateOnlyOpensTheTabWhileStopped() {
        controller.showEvaluateExpression(prefill: "x")
        XCTAssertEqual(host.debugTabShown, 0)
    }
}
