@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// The selection a command leaves behind, and the one undo brings back.
@MainActor
final class SelectionRestorationScenarioTests: XCTestCase {
    private func press(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], in textView: TextView) {
        send(keyEvent(keyCode: keyCode, flags: flags), to: textView)
    }

    private func inputView(of textView: TextView) -> TextInputView { textView.minimapViewForTesting.lineDataSource! }

    func testStartNewLineUndoesToWhereTheCaretsWere() {
        assertScenario("ab|cd\nx|y", "abcd\n|\nxy\n|") { self.inputView(of: $0).startNewLine() }
        assertScenario("a«b»cd\nx", "abcd\n|\nx") { self.inputView(of: $0).startNewLine() }
    }

    func testStartNewLineInAReadOnlyViewLeavesTheCaret() {
        let textView = makeFocusedTextView(text: "abcd")
        textView.selectedRange = NSRange(location: 1, length: 0)
        textView.isEditable = false
        inputView(of: textView).startNewLine()
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: 0))
        XCTAssertFalse(textView.undoManager?.canUndo ?? true)
    }

    func testSelectAllExtendsFromItsEnd() {
        let textView = makeFocusedTextView(text: "abcdef")
        // Leaves the anchor at the end of the document.
        textView.selectedRange = NSRange(location: 6, length: 0)
        press(TestKeyCode.leftArrow, .shift, in: textView)
        inputView(of: textView).selectAll(nil)
        press(TestKeyCode.leftArrow, .shift, in: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 5))
    }

    func testUndoingABackspaceRestoresTheDirectionOfTheSelection() {
        let textView = makeFocusedTextView(text: "abcdef")
        textView.selectedRange = NSRange(location: 4, length: 0)
        press(TestKeyCode.leftArrow, .shift, in: textView)
        press(TestKeyCode.leftArrow, .shift, in: textView)
        textView.deleteBackward()
        textView.undoManager?.undo()
        press(TestKeyCode.leftArrow, .shift, in: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: 3))
    }

    func testSelectNextOccurrenceStartsWithTheWordAtEveryCaret() {
        assertScenario("one| two\none |two", "«one» two\none «two»") { $0.selectNextOccurrence() }
        assertScenario("max_he|ight + max_height", "«max_height» + «max_height»") { textView in
            textView.selectNextOccurrence()
            textView.selectNextOccurrence()
        }
    }

    // MARK: - Navigation history

    func testGoingBackAfterEditingAboveReturnsToTheSameText() {
        let textView = makeFocusedTextView(text: (0 ..< 60).map { "line \($0)" }.joined(separator: "\n"))
        func lineAtCaret() -> String {
            let text = textView.text as NSString
            return text.substring(with: text.lineRange(for: textView.selectedRange)).trimmingCharacters(in: .newlines)
        }
        textView.selectedRange = (textView.text as NSString).range(of: "line 40")
        textView.recordNavigationCheckpoint()
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.insertText("\n")
        textView.insertText("\n")
        XCTAssertTrue(textView.navigateBack())
        XCTAssertEqual(lineAtCaret(), "line 40")
    }

    func testGoingBackToALineThatIsGoneGoesToTheClosestPlace() {
        let textView = makeFocusedTextView(text: (0 ..< 60).map { "line \($0)" }.joined(separator: "\n"))
        textView.selectedRange = (textView.text as NSString).range(of: "line 40")
        textView.recordNavigationCheckpoint()
        textView.text = "a\nb\nc"
        textView.selectedRange = NSRange(location: 0, length: 0)
        XCTAssertTrue(textView.navigateBack())
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 0))
    }
}
