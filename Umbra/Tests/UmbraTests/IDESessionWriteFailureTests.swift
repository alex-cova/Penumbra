import Foundation
import XCTest
@testable import Umbra

/// A session write that fails (no permission, a full disk) throws, leaves the previous session
/// file as it was, and is reported to the user once per run of failures.
@MainActor
final class IDESessionWriteFailureTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var files: IDESessionFiles!

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("IDESessionWriteFailureTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            files = IDESessionFiles(directory: directory)
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testAnUnwritableFolderThrowsAndKeepsThePreviousSnapshot() throws {
        let original = UUID()
        try files.saveWindows([IDEWindowSession(windowID: original)])
        let before = try Data(contentsOf: files.windowsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        XCTAssertThrowsError(try files.saveWindows([IDEWindowSession(windowID: UUID())])) { error in
            let failure = error as? IDESessionWriteError
            XCTAssertNotNil(failure)
            XCTAssertEqual(failure?.stage, .writing)
            XCTAssertTrue(failure?.isPermissionDenied == true, "\(error)")
            XCTAssertFalse(failure?.isDiskFull == true)
        }
        XCTAssertEqual(try Data(contentsOf: files.windowsURL), before)
        XCTAssertEqual(files.loadWindows().map(\.windowID), [original])
        XCTAssertThrowsError(try files.upsertWindow(IDEWindowSession(windowID: UUID())))
        XCTAssertThrowsError(try files.saveApp(IDEAppSessionRecord()))

        // Writable again: the next save goes through.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let replacement = UUID()
        try files.saveWindows([IDEWindowSession(windowID: replacement)])
        XCTAssertEqual(files.loadWindows().map(\.windowID), [replacement])
    }

    func testAMissingParentThatCannotBeCreatedIsADirectoryFailure() throws {
        let blocker = directory.appendingPathComponent("blocker")
        try Data("file".utf8).write(to: blocker)
        let nested = IDESessionFiles(directory: blocker.appendingPathComponent("sessions", isDirectory: true))
        XCTAssertThrowsError(try nested.saveWindows([])) { error in
            XCTAssertEqual((error as? IDESessionWriteError)?.stage, .directory)
        }
    }

    func testOutOfSpaceErrorsAreRecognisedAsDiskFull() {
        let cocoa = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)),
        ])
        let failure = IDESessionWriteError(url: files.windowsURL, stage: .writing, underlying: cocoa)
        XCTAssertTrue(failure.isDiskFull)
        XCTAssertEqual(failure.reason, "The disk is full.")
        let bare = IDESessionWriteError(
            url: files.windowsURL, stage: .writing,
            underlying: NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        )
        XCTAssertTrue(bare.isDiskFull)
        let quota = IDESessionWriteError(
            url: files.windowsURL, stage: .writing, underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT))
        )
        XCTAssertTrue(quota.isDiskFull)
    }

    func testTheReporterTellsOncePerRunOfFailuresAndAgainWhenWritingWorks() throws {
        let reporter = IDESessionWriteReporter()
        var posts: [(String, IDENotificationSeverity)] = []
        reporter.post = { title, _, severity in posts.append((title, severity)) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        XCTAssertFalse(reporter.record { try self.files.saveWindows([]) })
        XCTAssertFalse(reporter.record { try self.files.saveWindows([]) })
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.1, .error)
        XCTAssertNotNil(reporter.currentFailure)
        XCTAssertEqual(reporter.failureCount, 2)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        XCTAssertTrue(reporter.record { try self.files.saveWindows([]) })
        XCTAssertNil(reporter.currentFailure)
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.last?.1, .success)

        // A success with nothing to recover from says nothing.
        XCTAssertTrue(reporter.record { try self.files.saveWindows([]) })
        XCTAssertEqual(posts.count, 2)
    }

    /// `app.json` that could not be written is not remembered as saved, so the next save tries
    /// again instead of skipping an unchanged record.
    func testAppStateRetriesAFailedWrite() throws {
        let reporter = IDESessionWriteReporter()
        var posts = 0
        reporter.post = { _, _, _ in posts += 1 }
        let state = IDEAppState(files: files, preferences: nil, writeReporter: reporter)
        state.recentProjects = [URL(fileURLWithPath: "/tmp/one")]
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        state.save()
        XCTAssertNil(files.loadApp())
        XCTAssertEqual(posts, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        state.save()
        XCTAssertEqual(files.loadApp()?.recentProjects, [URL(fileURLWithPath: "/tmp/one")])
        XCTAssertEqual(posts, 2)
    }
}
