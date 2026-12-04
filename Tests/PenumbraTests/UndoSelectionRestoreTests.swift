import XCTest
@testable import Penumbra

/// Undo restores every caret, including after an edit that was not made by a multi-caret command
/// (found by `EditingFuzzTests`, seed 1).
@MainActor
final class UndoSelectionRestoreTests: XCTestCase {
    func testUndoOfAProgrammaticReplaceKeepsEverySecondaryCaret() {
        let textView = makeFocusedTextView(text: "abcd")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)]
        let before = textView.selectedRanges.sorted { $0.location < $1.location }
        XCTAssertEqual(before.count, 2)

        textView.replace(NSRange(location: 0, length: 0), withText: "X")
        textView.undoManager?.endUndoGrouping()
        XCTAssertEqual(textView.text, "Xabcd")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "abcd")
        XCTAssertEqual(textView.selectedRanges.sorted { $0.location < $1.location }, before)
    }

    func testUndoOfAProgrammaticReplaceKeepsTheMultiCaretPrimary() {
        let textView = makeFocusedTextView(text: "abcd")
        textView.selectedRanges = [NSRange(location: 3, length: 0), NSRange(location: 1, length: 0)]
        let primaryBefore = textView.selectedRange

        textView.replace(NSRange(location: 0, length: 0), withText: "X")
        textView.undoManager?.endUndoGrouping()
        textView.undoManager?.undo()
        XCTAssertEqual(textView.selectedRange, primaryBefore)
    }
}
