import Foundation
import XCTest
@testable import Umbra

@MainActor
final class AuditSessionWriteTemporaryTests: XCTestCase {
    func testDeniedAtomicWriteKeepsPriorSnapshotWithoutReportingFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-session-write-audit-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let files = IDESessionFiles(directory: directory)
        let original = UUID()
        let replacement = UUID()
        files.saveWindows([IDEWindowSession(windowID: original)])
        XCTAssertEqual(files.loadWindows().first?.windowID, original)
        let before = try Data(contentsOf: files.windowsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try Data("probe".utf8).write(to: directory.appendingPathComponent("probe"), options: .atomic))
        files.saveWindows([IDEWindowSession(windowID: replacement)])
        let after = try Data(contentsOf: files.windowsURL)
        print("AUDIT prior snapshot unchanged=\(before == after), saved window still original=\(files.loadWindows().first?.windowID == original), saveWindows reports no result")
        XCTAssertEqual(before, after)
        XCTAssertEqual(files.loadWindows().first?.windowID, original)
    }
}
