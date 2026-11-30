@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// `TextViewState` detected the file's line endings but `setState` never applied them, so Enter
/// and pasted text wrote bare LFs into CRLF and CR files.
@MainActor
final class DetectedLineEndingsTests: XCTestCase {
    private func makeTextView(_ text: String) -> TextView {
        makeFocusedTextView(text: text)
    }

    func testSetStateAppliesTheDetectedLineEndings() {
        XCTAssertEqual(makeTextView("a\r\nb\r\nc").lineEndings, .crlf)
        XCTAssertEqual(makeTextView("a\rb\rc").lineEndings, .cr)
        XCTAssertEqual(makeTextView("a\nb\nc").lineEndings, .lf)
    }

    func testEnterInACRLFDocumentInsertsCRLF() {
        let textView = makeTextView("one\r\ntwo")
        textView.selectedRange = NSRange(location: 3, length: 0)
        textView.insertText("\n")
        XCTAssertEqual(textView.text, "one\r\n\r\ntwo")
    }

    func testEnterInACRDocumentInsertsCR() {
        let textView = makeTextView("one\rtwo")
        textView.selectedRange = NSRange(location: 3, length: 0)
        textView.insertText("\n")
        XCTAssertEqual(textView.text, "one\r\rtwo")
    }

    func testInsertedLineFeedsFollowTheDocument() {
        let textView = makeTextView("one\r\ntwo")
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.insertText("pasted one\npasted two\n")
        XCTAssertEqual(textView.text, "pasted one\r\npasted two\r\none\r\ntwo")
    }

    func testTextWithoutLineBreaksGetsTheDefaultInsteadOfThePreviousDocumentsEndings() {
        let textView = makeTextView("a\r\nb")
        XCTAssertEqual(textView.lineEndings, .crlf)
        textView.setState(TextViewState(text: "no breaks", theme: DefaultTheme()))
        XCTAssertEqual(textView.lineEndings, .lf)
        textView.defaultLineEndings = .crlf
        textView.setState(TextViewState(text: "still none", theme: DefaultTheme()))
        XCTAssertEqual(textView.lineEndings, .crlf)
    }
}
