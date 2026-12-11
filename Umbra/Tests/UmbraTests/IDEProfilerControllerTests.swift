import JavaIntelligence
import XCTest
@testable import Umbra

/// The profiler controller against a fake host: no window, no tabs.
@MainActor
final class IDEProfilerControllerTests: XCTestCase {

    @MainActor
    private final class FakeHost: IDEProfilerHost {
        var projectRootURL: URL?
        var isDarkEditorTheme = false
        var sourceRoots: [URL] = []
        var indexed: [String: URL] = [:]
        var problems: [String] = []
        var revealed: [(URL, Int)] = []
        var opened: [URL] = []
        var annotationRefreshes = 0
        var hexReopened: [UUID] = []
        var settingsShown = 0

        func debugSourceRoots() -> [URL] { sourceRoots }
        func projectJDK() async -> JDKInstallation? { nil }
        func indexedSourceFile(ofClass qualifiedName: String) async -> URL? { indexed[qualifiedName] }
        func reportRunProblem(_ message: String) { problems.append(message) }
        func revealSource(file: URL, line: Int) { revealed.append((file, line)) }
        func openSource(file: URL) async { opened.append(file) }
        func openProfile(recordings: [URL], title: String, runID: String?, project: URL?) {}
        func showJavaSettings() { settingsShown += 1 }
        func reopenProfileTabAsHex(documentID: UUID) { hexReopened.append(documentID) }
        func refreshAnnotationColumns() { annotationRefreshes += 1 }
    }

    private var root: URL!
    private var host: FakeHost!
    private var controller: IDEProfilerController!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("profiler-controller-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        host = FakeHost()
        host.projectRootURL = root
        host.sourceRoots = [root]
        controller = IDEProfilerController()
        controller.attach(host: host)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Class names

    func testNestedAndLambdaClassesLiveInTheirTopLevelFile() {
        XCTAssertEqual(IDEProfilerController.topLevelClassName(of: "app.Outer$Inner"), "app.Outer")
        XCTAssertEqual(IDEProfilerController.topLevelClassName(of: "app.Cart$$Lambda/0x01"), "app.Cart")
        XCTAssertEqual(IDEProfilerController.sourcePath(ofClass: "app.Spin$Worker"), "app/Spin.java")
    }

    // MARK: - Opening a frame

    func testAFrameOfAProjectClassOpensItsFileAtTheLine() throws {
        let file = root.appendingPathComponent("app/Spin.java")
        try "class Spin {}".write(to: file, atomically: true, encoding: .utf8)
        controller.openFrame(className: "app.Spin$Worker", line: 12)
        XCTAssertEqual(host.revealed.map(\.0), [file])
        XCTAssertEqual(host.revealed.map(\.1), [12])
        XCTAssertTrue(host.problems.isEmpty)
    }

    func testAFrameWithoutALineJustOpensTheFile() async throws {
        let file = root.appendingPathComponent("app/Spin.java")
        try "class Spin {}".write(to: file, atomically: true, encoding: .utf8)
        controller.openFrame(className: "app.Spin", line: 0)
        for _ in 0..<100 where host.opened.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(host.opened, [file])
        XCTAssertTrue(host.revealed.isEmpty)
    }

    func testAFrameOutsideTheRootsFallsBackToTheIndex() async throws {
        let generated = root.appendingPathComponent("generated/Gen.java")
        host.indexed["app.Gen"] = generated
        controller.openFrame(className: "app.Gen$1", line: 3)
        for _ in 0..<100 where host.revealed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(host.revealed.map(\.0), [generated])
        XCTAssertEqual(host.revealed.map(\.1), [3])
    }

    func testALibraryFrameSaysThereIsNoFileToOpen() async throws {
        controller.openFrame(className: "org.lib.Thing", line: 9)
        for _ in 0..<100 where host.problems.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(host.problems.count, 1)
        XCTAssertTrue(host.problems[0].contains("org.lib.Thing"))
        XCTAssertTrue(host.revealed.isEmpty)
    }

    // MARK: - Sessions and hints

    func testASessionNotInATabDoesNotDriveTheEditorHints() {
        let baseline = controller.makeSession(recordings: [], title: "baseline", runID: nil)
        controller.queryChanged(baseline)
        XCTAssertNil(controller.hintsSession)
    }

    func testClosingTheFollowedTabStopsTheHintsAndRepaintsTheEditors() {
        let documentID = UUID()
        let session = controller.makeSession(recordings: [], title: "run", runID: nil)
        controller.sessions.register(session, for: documentID)
        controller.hintsSession = session
        let before = host.annotationRefreshes
        let removed = controller.removeSession(for: documentID)
        XCTAssertTrue(removed === session)
        XCTAssertNil(controller.hintsSession)
        XCTAssertGreaterThan(host.annotationRefreshes, before)
        XCTAssertNil(controller.removeSession(for: documentID))
    }

    func testHintsOwnNothingWithoutAProfile() {
        XCTAssertFalse(controller.hintsOwnAnnotations(of: root.appendingPathComponent("app/Spin.java")))
        XCTAssertTrue(controller.heatBackgrounds(forFile: root.appendingPathComponent("app/Spin.java"), avoiding: []).isEmpty)
    }

    func testAnOpenAsHexRequestNamesTheTabOfTheSession() {
        let documentID = UUID()
        let session = controller.makeSession(recordings: [], title: "run", runID: nil)
        controller.sessions.register(session, for: documentID)
        session.openAsHex?()
        XCTAssertEqual(host.hexReopened, [documentID])
        session.chooseJDK?()
        XCTAssertEqual(host.settingsShown, 1)
    }

    func testRecentProfilesNeedAProject() {
        host.projectRootURL = nil
        XCTAssertTrue(controller.recentProfiles().isEmpty)
    }
}
