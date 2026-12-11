import Foundation
import XCTest
@testable import Umbra

/// Launch restores every stored window: the first window queues one more for each of the others,
/// and each of those takes its stored session when it bootstraps.
@MainActor
final class IDERestoreWindowsTests: XCTestCase, @unchecked Sendable {
    private var opened = 0
    private let registry = IDEWindowRegistry.shared

    override func setUp() {
        MainActor.assumeIsolated {
            registry.resetOpeningForTests()
            opened = 0
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            registry.resetOpeningForTests()
        }
    }

    private func session(_ width: Double) -> IDEWindowSession {
        IDEWindowSession(windowID: UUID(), sidebarWidth: width)
    }

    func testEachQueuedWindowOpensOneWindowAndHandsOutItsOwnSessionInOrder() {
        registry.setOpenWindowAction { [self] in opened += 1 }

        registry.queueRestoredWindows([session(1), session(2)])

        XCTAssertEqual(opened, 2, "one window per stored session")
        XCTAssertEqual(registry.takeRestoreSession()?.sidebarWidth, 1)
        XCTAssertEqual(registry.takeRestoreSession()?.sidebarWidth, 2)
        XCTAssertNil(registry.takeRestoreSession(), "each session goes to one window")
    }

    func testWindowsQueuedBeforeOpenWindowIsWiredOpenWhenItIs() {
        registry.queueRestoredWindows([session(1), session(2), session(3)])
        XCTAssertNil(registry.takeRestoreSession(), "nothing is handed out before its window exists")

        registry.setOpenWindowAction { [self] in opened += 1 }

        XCTAssertEqual(opened, 3)
        XCTAssertEqual(registry.takeRestoreSession()?.sidebarWidth, 1)
    }

    func testQueuingNothingOpensNothing() {
        registry.setOpenWindowAction { [self] in opened += 1 }

        registry.queueRestoredWindows([])

        XCTAssertEqual(opened, 0)
        XCTAssertNil(registry.takeRestoreSession())
    }

    /// A file dropped on the Dock icon of a closed app arrives before any window exists and is
    /// held in `pendingOpens`: the first window must not restore the last project for it.
    func testAFileOpenedBeforeTheFirstWindowStopsItRestoring() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("IDERestoreWindowsTests-\(UUID().uuidString).txt")
        try "hello\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }

        registry.open(urls: [file])

        XCTAssertFalse(registry.shouldRestoreLastWindow)
    }

    /// Same for a folder: it alone becomes the first window's project.
    func testAFolderOpenedBeforeTheFirstWindowStopsItRestoring() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("IDERestoreWindowsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        registry.open(urls: [folder])

        XCTAssertFalse(registry.shouldRestoreLastWindow)
    }

    func testARestoreJobIsNotTakenByAFolderOrFileRequest() {
        registry.setOpenWindowAction { [self] in opened += 1 }
        registry.queueRestoredWindows([session(7)])
        // An ordinary New Window queued behind it.
        XCTAssertTrue(registry.openNewWindow())

        XCTAssertEqual(registry.takeRestoreSession()?.sidebarWidth, 7)
        XCTAssertNil(registry.takeRestoreSession(), "the plain New Window carries no session")
        XCTAssertEqual(opened, 2)
    }
}
