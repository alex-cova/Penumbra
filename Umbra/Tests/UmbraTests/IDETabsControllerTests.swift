import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// The tab and pane operations over a real `EditorWorkbench` and a recording host: no window, no editors.
@MainActor
final class IDETabsControllerTests: XCTestCase {
    private final class FakeHost: IDETabsHost {
        var closed: [UUID] = []
        var discarded: [UUID] = []
        var activated: [UUID] = []
        var rebuilds = 0
        var welcomeRefreshes = 0
        var workbenchSyncs = 0
        weak var workbench: EditorWorkbench?

        func host(for paneID: UUID) -> IDEEditorPaneHost { fatalError("these operations need no editor") }
        func discardHost(for paneID: UUID) { discarded.append(paneID) }
        func rebuildLayoutHosts(animated: Bool) { rebuilds += 1 }
        func activatePane(_ paneID: UUID) { activated.append(paneID) }
        func refreshPresentation() {}
        func focusActiveEditor() {}
        func closeDocument(_ documentID: UUID, in pane: EditorPane) {
            closed.append(documentID)
            pane.closeDocument(documentID)
        }
        func showDocument(in pane: EditorPane, host: IDEEditorPaneHost) {}
        func syncTextViewToDocument(_ textView: TextView, document: WorkbenchDocument, from host: IDEEditorPaneHost) {}
        func canSplitActivePane(along edge: EditorSplitEdge) -> Bool { true }
        func syncWorkbenchToServices() { workbenchSyncs += 1 }
        func syncPaneToServices(_ pane: EditorPane) {}
        func leaveOverlaysForEditor() {}
        func refreshWelcome() { welcomeRefreshes += 1 }
    }

    private var workbench: EditorWorkbench!
    private var host: FakeHost!
    private var tabs: IDETabsController!

    override func setUp() async throws {
        workbench = EditorWorkbench()
        host = FakeHost()
        tabs = IDETabsController(workbench: workbench)
        tabs.attach(host: host)
    }

    private func openThree() -> [WorkbenchDocument] {
        let documents = (1...3).map { WorkbenchDocument(displayName: "doc\($0)") }
        documents.forEach { workbench.openDocument($0) }
        return documents
    }

    func testCloseOtherTabsClosesEveryTabButTheOne() {
        let documents = openThree()
        tabs.closeOtherTabs(documents[1].id, in: workbench.activePaneID)
        XCTAssertEqual(Set(host.closed), [documents[0].id, documents[2].id])
    }

    func testCloseTabsToRightClosesOnlyTheTabsAfter() {
        let documents = openThree()
        tabs.closeTabsToRight(documents[0].id, in: workbench.activePaneID)
        XCTAssertEqual(host.closed, [documents[1].id, documents[2].id])
    }

    func testCloseAllTabsClosesEachOne() {
        let documents = openThree()
        tabs.closeAllTabs(in: workbench.activePaneID)
        XCTAssertEqual(Set(host.closed), Set(documents.map(\.id)))
    }

    func testReorderMovesATabWithinItsPane() {
        let documents = openThree()
        tabs.reorderTab(documents[0].id, in: workbench.activePaneID, to: 2)
        XCTAssertEqual(workbench.activePane.documents.map(\.id), [documents[1].id, documents[2].id, documents[0].id])
    }

    func testUnsplitKeepsOnePaneAndDiscardsTheHostsOfTheOthers() {
        let first = workbench.activePaneID
        let second = workbench.splitActivePane(edge: .trailing)
        XCTAssertEqual(workbench.panes.count, 2)
        tabs.unsplit(from: first)
        XCTAssertEqual(workbench.panes.map(\.id), [first])
        XCTAssertEqual(host.discarded, [second.id])
        XCTAssertEqual(host.rebuilds, 1)
        XCTAssertEqual(host.welcomeRefreshes, 1)
        XCTAssertEqual(host.workbenchSyncs, 1)
    }

    func testClosingTheActivePaneDiscardsItsHost() {
        let first = workbench.activePaneID
        let second = workbench.splitActivePane(edge: .trailing)
        tabs.closeActivePane()
        XCTAssertEqual(host.discarded, [second.id])
        XCTAssertEqual(workbench.panes.map(\.id), [first])
    }
}
