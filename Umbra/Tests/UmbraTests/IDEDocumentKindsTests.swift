import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// The registry `showDocument` and `openDocument` consult for tabs that have a viewer of their own.
@MainActor
final class IDEDocumentKindsTests: XCTestCase {
    func testEveryKindWithAViewerHasAHandlerAndTextHasNone() {
        let kinds: [WorkbenchDocumentContentKind] = [.image, .diff, .diagram, .binary, .profile, .heapDump, .multiBuffer]
        for kind in kinds {
            XCTAssertNotNil(IDEWorkspace.documentKindHandlers[kind], "\(kind) has no handler")
        }
        XCTAssertNil(IDEWorkspace.documentKindHandlers[.text])
        XCTAssertEqual(IDEWorkspace.documentKindHandlers.count, kinds.count)
    }

    func testInterceptorsClaimOnlyTheirFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kinds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = directory.appendingPathComponent("a.txt")
        try "hello".write(to: text, atomically: true, encoding: .utf8)
        let recording = directory.appendingPathComponent("run.jfr")
        try Data("FLR\0".utf8).write(to: recording)
        let sqlite = directory.appendingPathComponent("db.sqlite")
        try Data("SQLite format 3\0".utf8 + Data(count: 100)).write(to: sqlite)

        func claimers(_ url: URL) -> Int { IDEWorkspace.fileOpenInterceptors.filter { $0.claims(url) }.count }
        XCTAssertEqual(claimers(text), 0)
        XCTAssertEqual(claimers(recording), 1)
        XCTAssertEqual(claimers(sqlite), 1)
    }
}
