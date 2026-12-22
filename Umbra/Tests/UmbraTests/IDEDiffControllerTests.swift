import AppKit
import Penumbra
import XCTest
@testable import Umbra

/// Diff tabs over a real `EditorWorkbench` and a recording host: no window, no editors.
@MainActor
final class IDEDiffControllerTests: XCTestCase {
    private final class FakeHost: FakeEditorWindow, IDEDiffHost {
        let gitStatus = IDEGitStatusModel()
        var selected: [UUID] = []
        var presented: [UUID] = []
        var detached = 0
        var notices: [String] = []
        weak var workbench: EditorWorkbench?

        func selectTab(_ documentID: UUID, in paneID: UUID?) { selected.append(documentID) }
        func presentDiffDocument(_ document: WorkbenchDocument) {
            workbench?.openDocument(document)
            presented.append(document.id)
        }
        func refreshTabPresentation() {}
        func detachDiffViewer(_ session: IDEDiffSession, in paneID: UUID) { detached += 1 }
        func detachMergeViewer(_ session: IDEMergeSession, in paneID: UUID) {}
        func showGitNotice(_ title: String, _ detail: String) { notices.append(title) }
        func askToOverwriteChangedFile(named name: String) -> Bool { false }
        func openDiffTarget(_ url: URL, selecting range: NSRange) async {}
    }

    private var workbench: EditorWorkbench!
    private var host: FakeHost!
    private var pasteboard: NSPasteboard!
    private var diffs: IDEDiffController!

    override func setUp() async throws {
        workbench = EditorWorkbench()
        host = FakeHost()
        host.workbench = workbench
        pasteboard = NSPasteboard(name: NSPasteboard.Name("umbra.test.\(UUID().uuidString)"))
        diffs = IDEDiffController(workbench: workbench, pasteboard: pasteboard)
        diffs.attach(host: host)
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
    }

    private let request = IDEDiffRequest.clipboard("left", path: nil, text: "right", name: "a.txt")

    func testOpeningTheSameRequestTwiceSelectsItsTab() throws {
        diffs.openDiff(request)
        diffs.openDiff(request)

        XCTAssertEqual(host.presented.count, 1)
        XCTAssertEqual(host.selected, host.presented)
        XCTAssertEqual(diffs.sessions.diffs.count, 1)
    }

    func testClosingATabDetachesAndDropsItsSession() throws {
        diffs.openDiff(request)
        let id = try XCTUnwrap(host.presented.first)

        diffs.closeDiffSession(id, in: workbench.activePane)

        XCTAssertNil(diffs.sessions.session(for: id))
        XCTAssertEqual(host.detached, 1)
    }

    func testAnUnsavedBufferWinsOverTheFileOnDisk() async throws {
        let url = URL(fileURLWithPath: "/tmp/umbra-diff-controller/a.txt").standardizedFileURL
        let document = WorkbenchDocument(displayName: "a.txt")
        document.url = url
        document.isDirty = true
        workbench.openDocument(document)
        host.openBuffers[url] = "unsaved"

        let session = diffs.makeEmbeddedDiffSession(request, siblings: [])
        let load = try XCTUnwrap(session.loadContent)

        guard case .text(let text) = await load(.workingTree(path: url.path)) else {
            return XCTFail("expected the live buffer")
        }
        XCTAssertEqual(text, "unsaved")
        XCTAssertNotNil(session.readOnlyReasonProvider?(url.path))
    }

    func testAnEmptyClipboardSaysSo() {
        pasteboard.clearContents()

        diffs.compareActiveFileWithClipboard()

        XCTAssertEqual(host.notices, ["Clipboard Is Empty"])
        XCTAssertTrue(diffs.sessions.isEmpty)
    }
}
