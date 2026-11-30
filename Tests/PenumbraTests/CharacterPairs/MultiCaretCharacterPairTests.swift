@preconcurrency import AppKit
import XCTest
@testable import Penumbra

/// Character pairs typed at several carets (audit:
/// `docs/audit/core-editor/evidence/multicaret-pair-fixture.swift`, which left one caret at offset 4
/// and then typed `X` into the wrong line). Every caret pairs on its own text, stays between its
/// own pair, and the whole keystroke is one undo step.
@MainActor
final class MultiCaretCharacterPairTests: XCTestCase {
    private static let pairs: [CharacterPair] = [
        BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket),
        BasicCharacterPair(leading: "\"", trailing: "\"", kind: .quote),
        BasicCharacterPair(leading: "[", trailing: "]", kind: .bracket),
    ]

    private func makeView(_ text: String, _ selections: [NSRange]) -> TextView {
        let textView = makeFocusedTextView(text: text)
        textView.characterPairs = Self.pairs
        textView.selectedRanges = selections
        return textView
    }

    private func caret(_ location: Int) -> NSRange { NSRange(location: location, length: 0) }

    func testTheAuditFixtureKeepsBothCaretsBetweenTheirPairs() {
        let textView = makeView("a\nb", [caret(1), caret(3)])

        textView.insertText("(")
        XCTAssertEqual(textView.text, "a()\nb()")
        XCTAssertEqual(textView.selectedRanges, [caret(2), caret(6)])

        textView.insertText("X")
        XCTAssertEqual(textView.text, "a(X)\nb(X)")
        XCTAssertEqual(textView.selectedRanges, [caret(3), caret(8)])
    }

    func testTypingTheClosingCharacterStepsOverItAtEveryCaret() {
        let textView = makeView("a\nb", [caret(1), caret(3)])
        textView.insertText("(")
        textView.insertText(")")
        XCTAssertEqual(textView.text, "a()\nb()")
        XCTAssertEqual(textView.selectedRanges, [caret(3), caret(7)])
    }

    func testSelectionsAreWrappedAndStaySelected() {
        let textView = makeView("one two\nthree", [NSRange(location: 0, length: 3), NSRange(location: 8, length: 5)])
        textView.insertText("[")
        XCTAssertEqual(textView.text, "[one] two\n[three]")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 3), NSRange(location: 11, length: 5)])
    }

    /// A caret in front of an identifier does not pair, the other does; both keep their place.
    func testEachCaretIsJudgedOnItsOwnText() {
        let textView = makeView("x \nfoo", [caret(2), caret(3)])
        textView.insertText("(")
        XCTAssertEqual(textView.text, "x ()\n(foo")
        XCTAssertEqual(textView.selectedRanges, [caret(3), caret(6)])
    }

    func testQuotesPairAtEveryCaretAndUnicodeOffsetsHold() {
        let textView = makeView("é = \n👩🏽‍💻 = ", [caret(4), caret(5 + 7 + 3)])
        textView.insertText("\"")
        XCTAssertEqual(textView.text, "é = \"\"\n👩🏽‍💻 = \"\"")
        XCTAssertEqual(textView.selectedRanges, [caret(5), caret(18)])
    }

    func testOneUndoRestoresTextAndEveryCaretAndRedoReapplies() {
        let textView = makeView("a\nb\nc", [caret(1), caret(3), caret(5)])
        textView.insertText("(")
        XCTAssertEqual(textView.text, "a()\nb()\nc()")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "a\nb\nc")
        XCTAssertEqual(textView.selectedRanges, [caret(1), caret(3), caret(5)])

        textView.undoManager?.redo()
        XCTAssertEqual(textView.text, "a()\nb()\nc()")
    }

    func testOneCaretStillUsesTheSingleCaretPath() {
        let textView = makeView("a", [caret(1)])
        textView.insertText("(")
        XCTAssertEqual(textView.text, "a()")
        XCTAssertEqual(textView.selectedRange, caret(2))
    }

    func testAReadOnlyViewChangesNothing() {
        let textView = makeView("a\nb", [caret(1), caret(3)])
        textView.isEditable = false
        textView.insertText("(")
        XCTAssertEqual(textView.text, "a\nb")
    }
}
