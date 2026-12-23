@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// Programmatic edits (formatting, code actions, inlay hints, actions on save) must not land under an input
/// method's marked text.
@MainActor
final class CompositionGuardTests: XCTestCase {
    private let notFound = NSRange(location: NSNotFound, length: 0)

    private func makeView() -> (TextView, TextInputView) {
        let textView = makeFocusedTextView(text: "let x = 1\n")
        textView.selectedRange = NSRange(location: 0, length: 0)
        return (textView, textView.minimapViewForTesting.lineDataSource!)
    }

    func testAnEditIsRefusedWhileComposingAndTheCompositionSurvives() {
        let (textView, client) = makeView()
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        XCTAssertTrue(textView.isComposingText)
        let applied = TextEditApplicator.apply(replacements: [(NSRange(location: 4, length: 1), "y")], in: textView)
        XCTAssertFalse(applied)
        XCTAssertEqual(textView.text, "かlet x = 1\n")
        XCTAssertTrue(textView.isComposingText, "the composition is still open")
        client.insertText("か", replacementRange: notFound)
        XCTAssertEqual(textView.text, "かlet x = 1\n")
    }

    func testTheSameEditAppliesOnceCompositionEnds() {
        let (textView, client) = makeView()
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        client.insertText("か", replacementRange: notFound)
        XCTAssertFalse(textView.isComposingText)
        XCTAssertTrue(TextEditApplicator.apply(replacements: [(NSRange(location: 5, length: 1), "y")], in: textView))
        XCTAssertEqual(textView.text, "かlet y = 1\n")
    }

    /// Composes か after "abc " in "abc def\n".
    private func composing() -> (TextView, TextInputView) {
        let textView = makeFocusedTextView(text: "abc def\n")
        textView.selectedRange = NSRange(location: 4, length: 0)
        let client = textView.minimapViewForTesting.lineDataSource!
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        return (textView, client)
    }

    func testAnEditBeforeTheMarkedTextMovesIt() {
        let (textView, client) = composing()
        textView.replace(NSRange(location: 0, length: 1), withText: "X\nYZ")
        XCTAssertEqual(client.markedRange(), NSRange(location: 7, length: 1))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 8, length: 0), "the caret stays in the composition")
        client.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0), replacementRange: notFound)
        client.insertText("火", replacementRange: notFound)
        XCTAssertEqual(textView.text, "X\nYZbc 火def\n")
    }

    func testEditsAtTheEdgesOfTheMarkedTextLeaveItAlone() {
        let (textView, client) = composing()
        textView.replace(NSRange(location: 5, length: 0), withText: ">")
        textView.replace(NSRange(location: 4, length: 0), withText: "<")
        XCTAssertEqual(client.markedRange(), NSRange(location: 5, length: 1))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 6, length: 0))
        client.insertText("火", replacementRange: notFound)
        XCTAssertEqual(textView.text, "abc <火>def\n")
    }

    func testAMirroredEditMovesTheMarkedText() {
        let (textView, client) = composing()
        XCTAssertTrue(textView.applyMirroredEdit(NSRange(location: 0, length: 0), replacementText: "XX"))
        client.insertText("火", replacementRange: notFound)
        XCTAssertEqual(textView.text, "XXabc 火def\n")
    }

    func testABatchReplaceMovesTheMarkedText() {
        let (textView, client) = composing()
        textView.replaceText(in: BatchReplaceSet(replacements: [
            .init(range: NSRange(location: 5, length: 3), text: "D"), .init(range: NSRange(location: 0, length: 3), text: "ABCD"),
        ]))
        XCTAssertEqual(client.markedRange(), NSRange(location: 5, length: 1))
        XCTAssertEqual(textView.selectedRange, NSRange(location: 6, length: 0))
        client.insertText("火", replacementRange: notFound)
        XCTAssertEqual(textView.text, "ABCD 火D\n")
    }

    func testAnEditOverTheMarkedTextEndsTheComposition() {
        let (textView, client) = composing()
        textView.replace(NSRange(location: 3, length: 3), withText: "-")
        XCTAssertFalse(textView.isComposingText)
        client.insertText("!", replacementRange: notFound)
        XCTAssertEqual(textView.text, "abc-!ef\n")
    }

    func testAnEditMovesEveryCaretsMarkedText() {
        let textView = makeFocusedTextView(text: "a\nb\n")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)]
        let client = textView.minimapViewForTesting.lineDataSource!
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        textView.replace(NSRange(location: 0, length: 0), withText: "XX")
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 4, length: 0), NSRange(location: 7, length: 0)])
        client.insertText("火", replacementRange: notFound)
        XCTAssertEqual(textView.text, "XXa火\nb火\n")
    }

    func testAnEmptyEditListIsNotAFailure() {
        let (textView, _) = makeView()
        XCTAssertTrue(TextEditApplicator.apply(replacements: [], in: textView))
    }
}
