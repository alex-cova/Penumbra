import EditorIntelligence
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// What opening and closing a text tab sets off around it: recents, problems and the empty tab it
/// replaces. The characterization of the steps `openDocument` and `closeDocument` run.
@MainActor
final class IDEDocumentLifecycleTests: XCTestCase {
    private var directory: URL!
    private var workspace: IDEWorkspace!

    override func setUp() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        workspace = IDEWorkspace()
        workspace.bootstrap()
    }

    override func tearDown() async throws {
        workspace?.teardown()
        IDEWorkspace.isSessionPersistenceEnabled = true
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try "hello\n".write(to: url, atomically: true, encoding: .utf8)
        return url.standardizedFileURL
    }

    private func diagnostic() -> Diagnostic {
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Diagnostic(severity: .error, message: "boom", range: TextRange(start: position, end: position), source: "test")
    }

    func testOpeningRecordsTheFileAsRecentMostRecentFirst() async throws {
        let a = try file("a.txt")
        let b = try file("b.txt")
        await workspace.openDocument(from: a)
        await workspace.openDocument(from: b)
        XCTAssertEqual(Array(IDEAppState.shared.recentFiles.prefix(2)), [b, a])
        // Focusing a tab that is already open is not a new open: recents stay as they were.
        await workspace.openDocument(from: a)
        XCTAssertEqual(Array(IDEAppState.shared.recentFiles.prefix(2)), [b, a])
        XCTAssertFalse(workspace.showsWelcome)
    }

    func testClosingTheLastTabForAFileClearsItsProblems() async throws {
        let a = try file("a.txt")
        await workspace.openDocument(from: a)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        workspace.problems.setEditorDiagnostics([diagnostic()], for: a)
        workspace.problems.setInspectionDiagnostics([diagnostic()], for: a)
        workspace.closeTab(document.id)
        XCTAssertNil(workspace.problems.editorDiagnostics[a])
        XCTAssertNil(workspace.problems.inspectionDiagnostics[a])
    }

    func testClosingOneOfTwoPanesKeepsTheFilesProblems() async throws {
        let a = try file("a.txt")
        await workspace.openDocument(from: a)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        workspace.tabs.splitRight()
        let panes = workspace.workbench.panes.filter { $0.documents.contains { $0.id == document.id } }
        guard panes.count == 2 else { throw TestFailure("split did not share the document") }
        workspace.problems.setEditorDiagnostics([diagnostic()], for: a)
        workspace.closeTab(document.id, in: panes[1].id)
        XCTAssertNotNil(workspace.problems.editorDiagnostics[a], "still open in the other pane")
        workspace.closeTab(document.id, in: panes[0].id)
        XCTAssertNil(workspace.problems.editorDiagnostics[a])
    }
}
