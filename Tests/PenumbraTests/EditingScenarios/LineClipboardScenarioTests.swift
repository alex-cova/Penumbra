import AppKit
import XCTest
@testable import Penumbra

/// Copy / Cut with no selection act on whole lines; pasting such a copy inserts lines above the caret's line.
@MainActor
final class LineClipboardScenarioTests: XCTestCase {
    private static func input(_ textView: TextView) -> TextInputView {
        textView.window!.firstResponder as! TextInputView
    }

    private func clipboard() -> String? { EditorPasteboard.general.string }

    func testCopyWithoutASelectionCopiesTheWholeLine() {
        assertScenario("one\nt|wo\nthree", "one\nt|wo\nthree") { textView in
            Self.input(textView).copy(nil)
            XCTAssertEqual(self.clipboard(), "two\n")
        }
    }

    func testCopyOfALastLineWithoutABreakAddsOne() {
        assertScenario("a\nb|", "a\nb|") { textView in
            Self.input(textView).copy(nil)
            XCTAssertEqual(self.clipboard(), "b\n")
        }
    }

    func testCopyWithCaretsOnSeveralLinesCopiesEachLineOnce() {
        assertScenario("a|b\nc|d|\nef", "a|b\nc|d|\nef") { textView in
            Self.input(textView).copy(nil)
            XCTAssertEqual(self.clipboard(), "ab\ncd\n")
        }
    }

    func testCutWithoutASelectionRemovesTheLine() {
        assertScenario("one\nt|wo\nthree", "one\nt|hree") { textView in
            Self.input(textView).cut(nil)
            XCTAssertEqual(self.clipboard(), "two\n")
        }
    }

    func testPastingALineCopyInsertsItAboveTheCaretsLine() {
        assertScenario("one\ntwo\nth|ree", "one\ntwo\none\nth|ree") { textView in
            EditorPasteboard.general.setString("one\n", isLineCopy: true)
            Self.input(textView).paste(nil)
        }
    }

    func testPastingTheSameTextWithoutTheLineMarkerPastesAtTheCaret() {
        assertScenario("a|b", "a one\n|b") { textView in
            EditorPasteboard.general.string = " one\n"
            Self.input(textView).paste(nil)
        }
    }

    func testPastingALineCopyWithSeveralCaretsInsertsAtEachLine() {
        assertScenario("a|\nb|", "x\na|\nx\nb|") { textView in
            EditorPasteboard.general.setString("x\n", isLineCopy: true)
            Self.input(textView).paste(nil)
        }
    }

    func testACopyWithASelectionIsUnchanged() {
        assertScenario("one «two» three", "one «two» three") { textView in
            Self.input(textView).copy(nil)
            XCTAssertEqual(self.clipboard(), "two")
        }
    }

    func testCutThenPasteMovesALine() {
        assertScenario("a\nb|\nc", "b\na\nc|", checkUndo: false) { textView in // two edits, so no single-undo check
            Self.input(textView).cut(nil)       // "a\nc", caret on "c"
            textView.selectedRange = NSRange(location: 0, length: 0)
            Self.input(textView).paste(nil)     // "b\na\nc"
            textView.selectedRange = NSRange(location: 5, length: 0)
        }
    }

    func testCopyAndCutAreAvailableWithJustACaret() {
        let textView = makeFocusedTextView(text: "one\ntwo")
        textView.selectedRange = NSRange(location: 1, length: 0)
        let input = Self.input(textView)
        XCTAssertTrue(input.canPerformAction(#selector(NSText.copy(_:)), withSender: nil))
        XCTAssertTrue(input.canPerformAction(#selector(NSText.cut(_:)), withSender: nil))
    }
}
