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

    func testAnEmptyEditListIsNotAFailure() {
        let (textView, _) = makeView()
        XCTAssertTrue(TextEditApplicator.apply(replacements: [], in: textView))
    }
}
