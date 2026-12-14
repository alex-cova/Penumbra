@_spi(Benchmarks) import EditorIntelligence
@testable import Penumbra
import XCTest

/// A delayed content refresh must not copy another tab's state into the document it was scheduled for.
@MainActor
final class WorkbenchAdapterStaleRefreshTests: XCTestCase {
    func testRefreshAfterTheViewMovedOnLeavesTheEditedDocumentAlone() async throws {
        let workbench = EditorWorkbench()
        let first = WorkbenchDocument(displayName: "a", text: "alpha")
        let second = WorkbenchDocument(displayName: "b", text: "bravo bravo")
        workbench.openDocument(first)
        workbench.openDocument(second)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let clock = ManualDebounceTimer()
        let adapter = PenumbraWorkbenchEditorAdapter(
            workbench: workbench, textView: textView, debounceTimer: clock.timer)
        workbench.activePane.selectDocument(first.id)
        adapter.bindNavigationHistory(to: textView, document: first)
        textView.text = first.text

        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.insertText("x")
        try await waitUntil { clock.pendingSleeperCount > 0 }

        // The tab switches before the refresh runs, as a host does it.
        first.text = textView.text
        first.selectedRange = NSRange(location: 3, length: 0)
        workbench.activePane.selectDocument(second.id)
        adapter.bindNavigationHistory(to: textView, document: second)
        textView.text = second.text
        textView.selectedRange = NSRange(location: 7, length: 0)
        clock.advance(by: 5)
        try await waitUntil { clock.pendingSleeperCount == 0 }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(first.text, "xalpha")
        XCTAssertEqual(first.selectedRange, NSRange(location: 3, length: 0))
        withExtendedLifetime(adapter) {}
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
