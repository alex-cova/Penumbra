import XCTest
@testable import Penumbra

@MainActor
final class TimedUndoManagerTests: XCTestCase {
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

    func testFourthIsolatedEditDropsTheOldestGroupWhenCappedAtThree() {
        let textView = makeTextView()
        let undo = textView.undoManager as! TimedUndoManager
        undo.maxUndoGroups = 3

        insertIsolated(textView, "a")
        insertIsolated(textView, "b")
        insertIsolated(textView, "c")
        insertIsolated(textView, "d")
        XCTAssertEqual(textView.text, "abcd")

        undo.undo()
        undo.undo()
        undo.undo()
        XCTAssertEqual(textView.text, "a")
        XCTAssertFalse(undo.canUndo, "the first edit should have been discarded")
    }

    func testByteCapDropsOldestGroup() {
        let textView = makeTextView()
        let undo = textView.undoManager as! TimedUndoManager
        undo.maxUndoGroups = 100
        undo.maxUndoBytes = 2_500

        insertIsolated(textView, String(repeating: "x", count: 1_000))
        insertIsolated(textView, String(repeating: "y", count: 1_000))
        insertIsolated(textView, String(repeating: "z", count: 1_000))

        undo.undo()
        undo.undo()
        XCTAssertFalse(undo.canUndo)
        XCTAssertTrue(textView.text.contains("x"))
    }

    func testLoweringTheGroupCapAfterEditsEvictsOldestGroups() {
        let textView = makeTextView()
        let undo = textView.undoManager as! TimedUndoManager

        insertIsolated(textView, "a")
        insertIsolated(textView, "b")
        insertIsolated(textView, "c")
        insertIsolated(textView, "d")
        insertIsolated(textView, "e")
        XCTAssertEqual(textView.text, "abcde")

        undo.maxUndoGroups = 2
        undo.undo()
        undo.undo()
        XCTAssertEqual(textView.text, "abc")
        XCTAssertFalse(undo.canUndo, "lowering the cap must discard the oldest groups, not just the ledger")
    }

    func testTheDefaultCapKeepsALongSession() {
        let textView = makeTextView()
        let undo = textView.undoManager as! TimedUndoManager
        for _ in 0 ..< 1_500 {
            insertIsolated(textView, "a")
        }
        var steps = 0
        while undo.canUndo {
            undo.undo()
            steps += 1
        }
        XCTAssertEqual(steps, 1_500)
        XCTAssertEqual(textView.text, "")
    }

    func testMovingTheCaretWithTheKeyboardEndsTheTypingStep() {
        let textView = makeFocusedTextView(text: "")
        let textInputView = textView.minimapViewForTesting.lineDataSource!
        for character in "hel" { textView.insertText(String(character)) }
        textInputView.doCommand(by: #selector(NSResponder.moveLeft(_:)))
        textView.insertText("X")
        textInputView.doCommand(by: #selector(NSResponder.moveToEndOfLine(_:)))
        for character in "lo" { textView.insertText(String(character)) }
        XCTAssertEqual(textView.text, "heXllo")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "heXl")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "hel")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "")
    }

    func testASelectionSetInCodeKeepsTheEditsOfOneStepTogether() {
        let textView = makeFocusedTextView(text: "")
        textView.insertText("a")
        textView.undoManager?.beginUndoGrouping()
        textView.replace(NSRange(location: 1, length: 0), withText: "bc")
        textView.selectedRange = NSRange(location: 2, length: 0)
        textView.replace(NSRange(location: 0, length: 0), withText: "x")
        textView.undoManager?.endUndoGrouping()
        XCTAssertEqual(textView.text, "xabc")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "")
    }

    func testRemoveAllActionsClearsTheUndoStack() {
        let textView = makeTextView()
        insertIsolated(textView, "hello")
        XCTAssertTrue(textView.undoManager?.canUndo ?? false)
        textView.undoManager?.removeAllActions()
        XCTAssertFalse(textView.undoManager?.canUndo ?? true)
    }

    func testAnOverrideTakesUndoAndRedoWhateverAsksForThem() {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        textView.text = "abc"
        var calls: [String] = []
        var canUndo = true
        textView.undoOverride = TextUndoOverride(
            undo: { calls.append("undo") },
            redo: { calls.append("redo") },
            canUndo: { canUndo },
            canRedo: { false }
        )
        textView.undoManager?.undo()
        textView.undoManager?.redo()
        XCTAssertEqual(calls, ["undo", "redo"])
        XCTAssertTrue(textView.undoManager?.canUndo ?? false)
        XCTAssertFalse(textView.undoManager?.canRedo ?? true)
        canUndo = false
        XCTAssertFalse(textView.undoManager?.canUndo ?? true)

        textView.undoOverride = nil
        XCTAssertNil(textView.undoOverride)
        textView.replace(NSRange(location: 3, length: 0), withText: "d")
        XCTAssertTrue(textView.undoManager?.canUndo ?? false, "the text view's own steps are back")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "abc")
        XCTAssertEqual(calls, ["undo", "redo"])
    }
}
