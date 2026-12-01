@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// Dragging a selection to move it is one edit: one ⌘Z puts it back, and a host that refuses
/// either half of the move (a read-only region) stops the whole drop.
@MainActor
final class DragMoveUndoTests: XCTestCase {
    private final class Veto: TextViewDelegate {
        var refused: NSRange?
        func textView(_ textView: TextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard let refused else { return true }
            return NSIntersectionRange(range, refused).length == 0 && !(range.length == 0 && NSLocationInRange(range.location, refused))
        }
    }

    private func makeTextView(_ text: String) throws -> (TextView, TextInputView) {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(TextViewState(text: text, theme: DefaultTheme()))
        let input = try XCTUnwrap(textView.minimapViewForTesting.lineDataSource)
        return (textView, input)
    }

    func testMovingForwardIsOneUndoStep() throws {
        let (textView, input) = try makeTextView("foo bar baz")
        // Typing just before, still in an open typing group, must stay its own step.
        textView.replace(NSRange(location: 11, length: 0), withText: "!")
        XCTAssertTrue(input.moveDraggedText(from: NSRange(location: 0, length: 4), to: 8))
        XCTAssertEqual(textView.text, "bar foo baz!")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 4))
        let undoManager = try XCTUnwrap(textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(textView.text, "foo bar baz!", "one undo restores the whole move")
    }

    func testMovingBackwardIsOneUndoStep() throws {
        let (textView, input) = try makeTextView("foo bar baz")
        XCTAssertTrue(input.moveDraggedText(from: NSRange(location: 8, length: 3), to: 0))
        XCTAssertEqual(textView.text, "bazfoo bar ")
        let undoManager = try XCTUnwrap(textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(textView.text, "foo bar baz")
    }

    func testAHostVetoStopsTheWholeMove() throws {
        let (textView, input) = try makeTextView("foo bar baz")
        let veto = Veto()
        textView.editorDelegate = veto
        veto.refused = NSRange(location: 6, length: 5)
        XCTAssertFalse(input.moveDraggedText(from: NSRange(location: 0, length: 4), to: 8))
        XCTAssertEqual(textView.text, "foo bar baz")
        XCTAssertFalse(input.insertDroppedText("x", at: 9))
        XCTAssertEqual(textView.text, "foo bar baz")
    }
}
