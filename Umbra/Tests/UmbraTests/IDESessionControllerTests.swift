import Foundation
import XCTest
@testable import Umbra

/// When a window's session is written, over a recording host. Only the paths that must write nothing
/// are driven here: the real store is the app's own `windows.json`.
@MainActor
final class IDESessionControllerTests: XCTestCase {
    private final class FakeHost: IDESessionHost {
        var windowID = UUID()
        var isTornDown = false
        var isPristine = false
        var isAppTerminating = false
        var sessionRestoreTask: Task<Void, Never>?
        var events: [String] = []

        func makeSession(sidebarWidth: Double?, projectSidebarWidth: Double?, terminalHeight: Double?) -> IDEWindowSession {
            events.append("make")
            return .empty
        }
        func loadSession(_ session: IDEWindowSession) {
            events.append("load")
            sessionRestoreTask = Task { [weak self] in self?.events.append("restored") }
        }
        func adoptWindowID(_ id: UUID) { windowID = id; events.append("adopt") }
        func saveSharedState() { events.append("shared") }
        func forgetsFolderWhenClosing() -> Bool { events.append("forgets"); return false }
        func discardRecoveryCopies() { events.append("discard") }
    }

    private var host: FakeHost!
    private var controller: IDESessionController!
    private var savedFlag = true

    override func setUp() async throws {
        savedFlag = IDEWorkspace.isSessionPersistenceEnabled
        host = FakeHost()
        controller = IDESessionController()
        controller.attach(host: host)
    }

    override func tearDown() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = savedFlag
    }

    func testNothingIsWrittenWhenPersistenceIsOff() {
        IDEWorkspace.isSessionPersistenceEnabled = false
        controller.save()
        controller.saveForWindowClose()
        controller.saveForgettingFolder()
        XCTAssertEqual(host.events, [])
    }

    func testNothingIsWrittenForATornDownWindow() {
        IDEWorkspace.isSessionPersistenceEnabled = true
        host.isTornDown = true
        controller.save()
        controller.saveForWindowClose()
        controller.saveForgettingFolder()
        XCTAssertEqual(host.events, [])
    }

    func testClosingWhileQuittingLeavesTheStoredListAlone() {
        IDEWorkspace.isSessionPersistenceEnabled = true
        host.isAppTerminating = true
        controller.saveForWindowClose()
        XCTAssertEqual(host.events, [], "the whole list was stored before any window closed")
    }

    func testRestoreAdoptsTheStoredIDThenLoadsAndWaits() async {
        var session = IDEWindowSession.empty
        let id = UUID()
        session.windowID = id
        await controller.restoreAndWait(session)
        XCTAssertEqual(host.windowID, id)
        XCTAssertEqual(host.events, ["adopt", "load", "restored"])
    }

    func testASessionWithoutAnIDKeepsTheWindowsOwn() {
        let before = host.windowID
        controller.adopt(.empty)
        XCTAssertEqual(host.windowID, before)
        XCTAssertEqual(host.events, [])
    }
}
