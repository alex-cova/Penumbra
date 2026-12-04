import XCTest
@testable import Penumbra

/// Tests for the undo findings D1-D3 in docs/audit/text-editing/EDITOR_AUDIT.md.
/// D3 failed on `eb4e4ce5` and is fixed. D2 still fails and is recorded with `XCTExpectFailure` so the
/// suite stays green while the defect is open; the test turns into an error when it is fixed.
/// D1 could not be reproduced as a wrong eviction (see the note on its test).
@MainActor
final class UndoGroupingDefectTests: XCTestCase {
    private func makeTextView(text: String = "") -> TextView {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.theme = DefaultTheme()
        textView.text = text
        return textView
    }

    private func insertIsolated(_ textView: TextView, _ text: String) {
        let end = (textView.text as NSString).length
        textView.replace(NSRange(location: end, length: 0), withText: text)
        textView.undoManager?.endUndoGrouping()
    }

    private func undoableSteps(_ undo: UndoManager) -> Int {
        var steps = 0
        while undo.canUndo {
            undo.undo()
            steps += 1
        }
        return steps
    }

    // MARK: D1 - the byte ledger and undo/redo

    /// Characterization, not a reproduction. The ledger (`groupPayloadBytes`) is not adjusted by undo,
    /// redo or a discarded redo step, so it drifts from the real stack in both directions. In this
    /// scenario the count mismatch happens to evict the right group, so no wrong eviction was observed.
    /// A group that was undone and then dropped from the redo stack by a new edit must not stay in the
    /// byte ledger. Otherwise the ledger trims its own stale entries and the real stack keeps more than
    /// `maxUndoBytes`: here A+C+D = 6,000 bytes against a 5,000 cap, so A must go.
    func testByteCapStillEvictsTheOldestGroupAfterAnUndoDiscardedARedoStep() {
        let textView = makeTextView()
        let undo = textView.undoManager as! TimedUndoManager
        undo.maxUndoGroups = 100
        undo.maxUndoBytes = 5_000

        let chunk = String(repeating: "x", count: 1_000) // 2,000 bytes of payload
        insertIsolated(textView, chunk) // A
        insertIsolated(textView, chunk) // B
        undo.undo() // B moves to the redo stack
        insertIsolated(textView, chunk) // C discards B's redo step
        insertIsolated(textView, chunk) // D

        XCTAssertEqual(undoableSteps(undo), 2, "A must have been evicted: A+C+D exceeds the 5,000 byte cap")
    }

    // MARK: D2 - groups nest

    func testAnInnerGroupEndDoesNotCloseTheOuterStep() {
        XCTExpectFailure("D2: beginUndoGrouping is a no-op while a group is open, so an inner end closes the outer group. "
            + "Fix with the EditTransaction work (Phase 1.3), which owns its group.")
        let textView = makeTextView()
        let undo = textView.undoManager!
        undo.beginUndoGrouping()
        undo.beginUndoGrouping()
        textView.replace(NSRange(location: 0, length: 0), withText: "a")
        undo.endUndoGrouping() // inner
        textView.replace(NSRange(location: 1, length: 0), withText: "b")
        undo.endUndoGrouping() // outer
        XCTAssertEqual(textView.text, "ab")

        undo.undo()
        XCTAssertEqual(textView.text, "", "one undo must revert both edits of the outer group")
    }

    /// The raw begin/end pair keeps its "ensure open / close what is open" meaning (about 80 call sites rely on it),
    /// so the test above stays an expected failure. Code that needs an undo step to survive the edits inside it
    /// uses `performUndoStep`, which owns its group.
    func testAnUndoStepSurvivesEditsThatIsolateTheirOwnStep() {
        let textView = makeFocusedTextView(text: "hello world")
        let undo = textView.undoManager as! TimedUndoManager
        undo.removeAllActions()
        undo.performUndoStep {
            textView.selectedRange = NSRange(location: 0, length: 5)
            textView.deleteBackward()                 // several characters: isolates its own step when used alone
            textView.replace(NSRange(location: 0, length: 0), withText: "X")
            textView.replaceText(in: BatchReplaceSet(replacements: [
                BatchReplaceSet.Replacement(range: NSRange(location: 1, length: 1), text: "_"),
            ]))                                       // batch replace: isolates its own step when used alone
        }
        XCTAssertEqual(textView.text, "X_world")
        undo.undo()
        XCTAssertEqual(textView.text, "hello world", "one undo must revert everything done inside the step")
        XCTAssertFalse(undo.canUndo)
    }

    func testTheIdleTimerDoesNotCloseAnExplicitStep() {
        let textView = makeFocusedTextView(text: "")
        let undo = textView.undoManager as! TimedUndoManager
        undo.removeAllActions()
        undo.performUndoStep {
            textView.insertText("a")
            RunLoop.main.run(until: Date().addingTimeInterval(1.3)) // longer than the idle interval
            textView.insertText("b")
        }
        undo.undo()
        XCTAssertEqual(textView.text, "")
    }

    // MARK: D3 - a pause, not a fixed window, ends a typing step

    /// a at 0 s, b at 0.7 s, c at 1.2 s: the pause before c is 0.5 s, shorter than the 1 s idle interval,
    /// so all three belong to one step. A timer started at the first edit fires at 1.0 s and splits "c" off.
    func testTypingWithPausesShorterThanTheIntervalStaysOneStep() {
        let textView = makeFocusedTextView(text: "")
        textView.insertText("a")
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        textView.insertText("b")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        textView.insertText("c")
        XCTAssertEqual(textView.text, "abc")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "", "no pause reached 1 s, so one undo reverts everything")
    }

    func testAPauseLongerThanTheIntervalEndsTheStep() {
        let textView = makeFocusedTextView(text: "")
        textView.insertText("a")
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        textView.insertText("b")
        XCTAssertEqual(textView.text, "ab")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "a")
    }
}
