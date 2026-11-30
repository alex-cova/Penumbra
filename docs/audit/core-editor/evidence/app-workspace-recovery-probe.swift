import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

@MainActor
final class AuditRecoveryTemporaryTests: XCTestCase {
    func testWorkspaceSessionRoundTripForDirtyFileBackedText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-recovery-audit-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.txt")
        try "before\n".write(to: file, atomically: true, encoding: .utf8)
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.bootstrap()
        await workspace.openDocument(from: file)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let deadline = Date().addingTimeInterval(5)
        while host.textView.text != "before\n" && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(host.textView.text, "before\n")
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        XCTAssertTrue(document.isFileBacked)
        host.textView.replace(NSRange(location: 0, length: 6), withText: "edited")
        document.isDirty = true
        XCTAssertEqual(host.textView.text, "edited\n")
        let session = workspace.makeSession()
        let files = IDESessionFiles(directory: root.appendingPathComponent("sessions", isDirectory: true))
        files.saveWindows([session])
        let restoredSession = try XCTUnwrap(files.loadWindows().first)
        let restored = EditorWorkbench()
        restored.restore(from: try XCTUnwrap(restoredSession.restoration), languageResolver: IDELanguageSupport.languageResolver)
        try await restored.reloadFileBackedDocuments(languageResolver: IDELanguageSupport.fileBackedLanguageResolver, languageProvider: IDEWorkspace.languageProvider)
        let restoredDocument = try XCTUnwrap(restored.activePane.selectedDocument)
        let restoredView = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        restoredView.setState(try XCTUnwrap(restoredDocument.pendingState))
        print("AUDIT live=\(host.textView.text.debugDescription) restored=\(restoredView.text.debugDescription) disk=\((try String(contentsOf: file, encoding: .utf8)).debugDescription)")
        XCTAssertEqual(restoredView.text, "before\n", "Audit probe records current recovery behavior, not an accepted product expectation")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\n")
    }
}
