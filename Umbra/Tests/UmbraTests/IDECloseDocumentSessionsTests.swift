import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// What closing a tab releases, per kind of tab and per pane: the characterization of
/// `IDEWorkspace.closeDocument`, which every tab kind with a session of its own hangs off.
@MainActor
final class IDECloseDocumentSessionsTests: XCTestCase {
    private var directory: URL!
    private var workspace: IDEWorkspace!

    override func setUp() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("close-kinds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        workspace = IDEWorkspace()
        workspace.bootstrap()
    }

    override func tearDown() async throws {
        workspace?.teardown()
        IDEWorkspace.isSessionPersistenceEnabled = true
        try? FileManager.default.removeItem(at: directory)
    }

    private func request() -> IDEDiffRequest {
        IDEDiffRequest(
            left: IDEDiffSide(source: .text("a\n"), title: "L"),
            right: IDEDiffSide(source: .text("b\n"), title: "R"),
            filePath: nil,
            title: "x.txt (Test)"
        )
    }

    func testClosingADiffTabDropsItsSession() throws {
        workspace.diffs.openDiff(request())
        let document = try XCTUnwrap(workspace.workbench.allDocuments().first { $0.contentKind == .diff })
        XCTAssertNotNil(workspace.diffs.sessions.session(for: document.id))
        workspace.closeTab(document.id)
        XCTAssertNil(workspace.diffs.sessions.session(for: document.id))
        XCTAssertFalse(workspace.workbench.allDocuments().contains { $0.id == document.id })
    }

    func testClosingAHexTabDropsItsSession() async throws {
        let url = directory.appendingPathComponent("a.bin")
        try Data((0..<64).map { UInt8($0) } + [0, 0, 0]).write(to: url)
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        XCTAssertEqual(document.contentKind, .binary)
        XCTAssertNotNil(workspace.hexSessionStore.session(for: document.id))
        workspace.closeTab(document.id)
        XCTAssertNil(workspace.hexSessionStore.session(for: document.id))
    }

    /// A document shown in two panes keeps its hex session until the last of them closes.
    func testASharedHexTabKeepsItsSessionUntilTheLastPaneCloses() async throws {
        let url = directory.appendingPathComponent("shared.bin")
        try Data((0..<64).map { UInt8($0) } + [0, 0, 0]).write(to: url)
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        workspace.tabs.splitRight()
        let panes = workspace.workbench.panes.filter { $0.documents.contains { $0.id == document.id } }
        guard panes.count == 2 else {
            throw TestFailure("split did not share the document between panes")
        }
        workspace.closeTab(document.id, in: panes[1].id)
        XCTAssertNotNil(workspace.hexSessionStore.session(for: document.id), "still open in the other pane")
        workspace.closeTab(document.id, in: panes[0].id)
        XCTAssertNil(workspace.hexSessionStore.session(for: document.id))
    }
}
