import AppKit
import GitIntelligence
import SwiftUI
import XCTest
@testable import Umbra

/// The commit table in a real window, over a real repository.
@MainActor
final class IDEGitGraphTableTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var window: NSWindow?

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-table-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runner = SystemGitRunner()
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        window = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private final class Recorder {
        var selections: [(Set<String>, String?)] = []
        var opened: [String] = []
        var moreRequests = 0
        var menus: [(Set<String>, String)] = []
        var dropped: [(IDEGitOperand, IDEGitOperand)] = []
    }

    /// Shows the table for `store` in an off-screen window and returns its `NSTableView`.
    private func show(
        _ store: IDEGitHistoryStore, selection: Set<String> = [], recorder: Recorder
    ) async throws -> IDEGitTableView {
        let actions = IDEGitGraphTableActions(
            select: { recorder.selections.append(($0, $1)) },
            needsMore: { recorder.moreRequests += 1 },
            menu: { ids, clicked in recorder.menus.append((ids, clicked)); return NSMenu() },
            open: { recorder.opened.append($0) },
            revealRef: { _ in },
            canDrop: { IDEGitDropPerformer.accepts($0, onto: $1) },
            drop: { recorder.dropped.append(($0, $1)) }
        )
        let view = IDEGitGraphTableView(
            revision: store.revision, store: store, selection: selection, primary: selection.first, actions: actions
        )
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -3000, y: -3000))
        window.orderFront(nil)
        self.window = window
        var table: IDEGitTableView?
        try await waitUntil("the table") {
            table = Self.findTable(in: host)
            return table != nil
        }
        return try XCTUnwrap(table)
    }

    private static func findTable(in view: NSView) -> IDEGitTableView? {
        if let table = view as? IDEGitTableView { return table }
        for sub in view.subviews { if let found = findTable(in: sub) { return found } }
        return nil
    }

    private func loadedStore(_ count: Int) async throws -> IDEGitHistoryStore {
        try await IDEGitHistoryStoreTests.buildHistory(count, in: directory)
        let root = directory!
        let store = IDEGitHistoryStore(repository: { await GitRepository.discover(from: root) })
        store.reload()
        try await waitUntil("the first page") { !store.isLoading && store.revision > 0 }
        return store
    }

    func testTheTableHasOneRowPerCommitAndOnlyBuildsTheVisibleOnes() async throws {
        let store = try await loadedStore(300)
        let table = try await show(store, recorder: Recorder())
        XCTAssertEqual(table.numberOfRows, 300)
        XCTAssertEqual(table.numberOfColumns, IDEGitGraphColumn.allCases.count)
        let built = (0..<table.numberOfRows).filter { table.view(atColumn: 1, row: $0, makeIfNecessary: false) != nil }
        XCTAssertLessThan(built.count, 40, "a cell exists only for rows on screen")
        XCTAssertEqual(table.rowHeight, IDEGitGraphMetrics.standard.rowHeight)
    }

    func testTheStoreSelectionIsShownAndAUserSelectionIsReported() async throws {
        let store = try await loadedStore(50)
        let wanted = try XCTUnwrap(store.rows[3].id)
        let recorder = Recorder()
        let table = try await show(store, selection: [wanted], recorder: recorder)
        XCTAssertEqual(table.selectedRowIndexes, [3])
        XCTAssertTrue(recorder.selections.isEmpty, "applying the owner's selection is not a user selection")

        table.selectRowIndexes([5, 6], byExtendingSelection: false)
        let last = try XCTUnwrap(recorder.selections.last)
        XCTAssertEqual(last.0, [store.rows[5].id, store.rows[6].id])
        XCTAssertEqual(last.1, store.rows[6].id, "the last row chosen is the one the inspector shows")
    }

    func testARightClickMenuIsAskedForTheRowAndSelectsIt() async throws {
        let store = try await loadedStore(30)
        let recorder = Recorder()
        let table = try await show(store, recorder: recorder)
        table.selectRowIndexes([1], byExtendingSelection: false)
        let menu = table.menuProvider?(4)
        XCTAssertNotNil(menu)
        XCTAssertEqual(table.selectedRowIndexes, [4], "a row outside the selection is selected first")
        XCTAssertEqual(recorder.menus.last?.1, store.rows[4].id)

        table.selectRowIndexes([2, 3, 4], byExtendingSelection: false)
        _ = table.menuProvider?(3)
        XCTAssertEqual(recorder.menus.last?.0, Set([2, 3, 4].map { store.rows[$0].id }), "a row inside the selection keeps it")
    }

    func testTheWorkingTreeRowHasNoMenu() async throws {
        let store = try await loadedStore(10)
        store.setWorkingTreeChanges(2)
        try await waitUntil("the working-tree row") { store.rows.first?.isWorkingTree == true }
        let recorder = Recorder()
        let table = try await show(store, recorder: recorder)
        XCTAssertNil(table.menuProvider?(0))
        XCTAssertTrue(recorder.menus.isEmpty)
    }

    func testTheEndOfTheLoadedListAsksForMore() async throws {
        let store = try await loadedStore(400)
        let recorder = Recorder()
        let table = try await show(store, recorder: recorder)
        XCTAssertEqual(store.rows.count, 300)
        table.scrollRowToVisible(299)
        try await waitUntil("a request for more") { recorder.moreRequests > 0 }
    }

    func testReloadingKeepsTheRowAtTheTopWhenARowAppearsAboveIt() async throws {
        let store = try await loadedStore(300)
        let recorder = Recorder()
        let table = try await show(store, recorder: recorder)
        table.scrollRowToVisible(150)
        table.scroll(NSPoint(x: 0, y: table.rect(ofRow: 150).minY))
        let top = table.rows(in: table.visibleRect).location
        let topID = try XCTUnwrap(store.rows[top].id)

        store.setWorkingTreeChanges(3)
        try await waitUntil("the extra row") { store.rows.count == 301 }
        // Re-render the representable with the new revision, as SwiftUI would.
        let host = try XCTUnwrap(window?.contentView as? NSHostingView<IDEGitGraphTableView>)
        host.rootView = IDEGitGraphTableView(
            revision: store.revision, store: store, selection: [], primary: nil,
            actions: host.rootView.actions
        )
        try await waitUntil("the reload") { table.numberOfRows == 301 }
        let newTop = table.rows(in: table.visibleRect).location
        XCTAssertEqual(store.rows[newTop].id, topID, "the commit being read stays where it was")
    }

    func testInitialsOfAnAuthor() {
        XCTAssertEqual(IDEGitCell.initials(of: "Ada Lovelace"), "AL")
        XCTAssertEqual(IDEGitCell.initials(of: "grace"), "G")
        XCTAssertEqual(IDEGitCell.initials(of: "a.b.c"), "AB")
        XCTAssertEqual(IDEGitCell.initials(of: ""), "?")
    }

    // MARK: - Drag and drop

    /// Just enough of a drag for the table's delegate to read: a string on the pasteboard and a place.
    private final class FakeDrag: NSObject, NSDraggingInfo {
        let pasteboard: NSPasteboard
        var location = NSPoint(x: 5, y: 5)
        init(payload: String) {
            pasteboard = NSPasteboard(name: NSPasteboard.Name("drag-\(UUID().uuidString)"))
            pasteboard.clearContents()
            pasteboard.setString(payload, forType: .string)
        }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .generic }
        var draggingLocation: NSPoint { location }
        var draggedImageLocation: NSPoint { location }
        var draggedImage: NSImage? { nil }
        var draggingPasteboard: NSPasteboard { pasteboard }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }

    func testACommitRowIsDraggedAsItsHashAndTheWorkingTreeRowIsNot() async throws {
        let store = try await loadedStore(20)
        store.setWorkingTreeChanges(3)
        try await waitUntil("the working-tree row") { store.rows.first?.id == GitGraphLayout.workingTreeHash }
        let table = try await show(store, recorder: Recorder())
        let coordinator = try XCTUnwrap(table.dataSource as? IDEGitGraphTableView.Coordinator)
        XCTAssertNil(coordinator.tableView(table, pasteboardWriterForRow: 0), "uncommitted changes are not a commit to drag")
        let writer = try XCTUnwrap(coordinator.tableView(table, pasteboardWriterForRow: 3) as? NSPasteboardItem)
        let payload = try XCTUnwrap(writer.string(forType: .string))
        XCTAssertEqual(IDEGitOperand(payload: payload), .commit(try XCTUnwrap(store.rows[3].id)))
    }

    func testABranchDraggedOverACommitRowMayLandButACommitOnACommitMayNot() async throws {
        let store = try await loadedStore(20)
        let recorder = Recorder()
        let table = try await show(store, recorder: recorder)
        let coordinator = try XCTUnwrap(table.dataSource as? IDEGitGraphTableView.Coordinator)
        let hash = try XCTUnwrap(store.rows[4].id)

        let branch = FakeDrag(payload: IDEGitOperand.localBranch("topic").payload)
        XCTAssertEqual(coordinator.tableView(table, validateDrop: branch, proposedRow: 4, proposedDropOperation: .above), .generic)
        XCTAssertTrue(coordinator.tableView(table, acceptDrop: branch, row: 4, dropOperation: .on))
        XCTAssertEqual(recorder.dropped.count, 1)
        XCTAssertEqual(recorder.dropped[0].0, .localBranch("topic"))
        XCTAssertEqual(recorder.dropped[0].1, .commit(hash))

        let commit = FakeDrag(payload: IDEGitOperand.commit(hash).payload)
        XCTAssertEqual(coordinator.tableView(table, validateDrop: commit, proposedRow: 6, proposedDropOperation: .on), [])
        XCTAssertFalse(coordinator.tableView(table, acceptDrop: commit, row: 6, dropOperation: .on))

        let text = FakeDrag(payload: "not an operand")
        XCTAssertEqual(coordinator.tableView(table, validateDrop: text, proposedRow: 4, proposedDropOperation: .on), [])
        XCTAssertEqual(recorder.dropped.count, 1)
    }
}
