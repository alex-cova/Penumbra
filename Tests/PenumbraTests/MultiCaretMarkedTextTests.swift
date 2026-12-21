@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// An input method composing with several carets used to compose at the primary caret only and
/// drop the others. The marked text is now mirrored at every caret.
@MainActor
final class MultiCaretMarkedTextTests: XCTestCase {
    private let notFound = NSRange(location: NSNotFound, length: 0)

    private func makeTextView(_ text: String, carets: [Int]) -> (TextView, TextInputView) {
        let textView = makeFocusedTextView(text: text)
        textView.selectedRanges = carets.map { NSRange(location: $0, length: 0) }
        return (textView, textView.minimapViewForTesting.lineDataSource!)
    }

    func testCompositionAndCommitHappenAtEveryCaret() {
        let (textView, client) = makeTextView("a\nb", carets: [1, 3])
        client.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        XCTAssertEqual(textView.text, "ak\nbk")
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        XCTAssertEqual(textView.text, "aか\nbか")
        XCTAssertTrue(client.hasMarkedText())
        XCTAssertEqual(client.markedRange(), NSRange(location: 1, length: 1))
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 2, length: 0), NSRange(location: 5, length: 0)])

        client.insertText("か", replacementRange: notFound)
        XCTAssertEqual(textView.text, "aか\nbか")
        XCTAssertFalse(client.hasMarkedText())
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 2, length: 0), NSRange(location: 5, length: 0)])

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "a\nb", "composition and commit are one undo step")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)])
    }

    func testConversionSelectsTheClauseAtEveryCaretAndCommitsTheChoice() {
        let (textView, client) = makeTextView("x\ny", carets: [0, 2])
        client.setMarkedText("かんじ", selectedRange: NSRange(location: 0, length: 3), replacementRange: notFound)
        XCTAssertEqual(textView.text, "かんじx\nかんじy")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 0, length: 3), NSRange(location: 5, length: 3)])

        client.insertText("漢字", replacementRange: NSRange(location: 0, length: 3))
        XCTAssertEqual(textView.text, "漢字x\n漢字y")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 2, length: 0), NSRange(location: 6, length: 0)])
    }

    func testCancellingTheCompositionRestoresEveryCaret() {
        let (textView, client) = makeTextView("ab\ncd", carets: [1, 4])
        client.setMarkedText("ㅎ", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        XCTAssertEqual(textView.text, "aㅎb\ncㅎd")
        client.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: notFound)
        XCTAssertEqual(textView.text, "ab\ncd")
        XCTAssertFalse(client.hasMarkedText())
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 0), NSRange(location: 4, length: 0)])
    }

    func testOneCaretStillComposesAsBefore() {
        let (textView, client) = makeTextView("ab", carets: [1])
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        client.insertText("か", replacementRange: notFound)
        XCTAssertEqual(textView.text, "aかb")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 2, length: 0))
        XCTAssertNil(client.multiCaretMarkedRanges)
    }

    /// Choosing from the candidate list takes longer than the pause that ends a typing step.
    func testAPauseWhileComposingDoesNotSplitTheUndoStep() {
        for carets in [[1], [1, 3]] {
            let (textView, client) = makeTextView("a\nb", carets: carets)
            client.setMarkedText("かんじ", selectedRange: NSRange(location: 3, length: 0), replacementRange: notFound)
            RunLoop.main.run(until: Date().addingTimeInterval(1.3))
            client.insertText("漢字", replacementRange: notFound)
            XCTAssertEqual(textView.text, carets.count == 1 ? "a漢字\nb" : "a漢字\nb漢字")
            textView.undoManager?.undo()
            XCTAssertEqual(textView.text, "a\nb", "\(carets.count) carets")
            XCTAssertEqual(textView.selectedRanges.map(\.location), carets)
        }
    }

    func testTypingAfterACompositionIsItsOwnStepOnceThereWasAPause() {
        let (textView, client) = makeTextView("", carets: [0])
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        client.insertText("か", replacementRange: notFound)
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        textView.insertText("x")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "か")
    }
}
