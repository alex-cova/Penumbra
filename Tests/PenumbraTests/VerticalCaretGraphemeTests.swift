@preconcurrency import AppKit
@testable import Penumbra
import XCTest

/// ↑/↓ keep the UTF-16 column, so they used to stop inside grapheme clusters and between the
/// halves of a surrogate pair; typing there replaced the emoji with two U+FFFD.
@MainActor
final class VerticalCaretGraphemeTests: XCTestCase {
    private let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"

    private func makeTextView(_ text: String) -> (TextView, TextInputView) {
        let textView = makeFocusedTextView(text: text)
        return (textView, textView.minimapViewForTesting.lineDataSource!)
    }

    private func isGraphemeBoundary(_ location: Int, in text: String) -> Bool {
        let string = text as NSString
        guard location > 0 && location < string.length else {
            return true
        }
        return string.rangeOfComposedCharacterSequence(at: location).location == location
    }

    func testMovingUpAndDownNeverStopsInsideAGraphemeCluster() {
        let text = "\(family)\(family) e\u{301}\u{1F1EF}\u{1F1F5}\u{1F44D}\u{1F3FD}\nabcdefghijklmnopqrstuvwxyz\n\(family)\u{1F1FA}\u{1F1F8}"
        let (textView, textInputView) = makeTextView(text)
        let middleLineStart = (text as NSString).range(of: "abc").location
        for column in 0 ... 26 {
            textView.selectedRange = NSRange(location: middleLineStart + column, length: 0)
            textInputView.doCommand(by: #selector(NSResponder.moveUp(_:)))
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.location, in: text), "↑ from column \(column) stopped at \(textView.selectedRange.location)")
            textView.selectedRange = NSRange(location: middleLineStart + column, length: 0)
            textInputView.doCommand(by: #selector(NSResponder.moveDown(_:)))
            XCTAssertTrue(isGraphemeBoundary(textView.selectedRange.location, in: text), "↓ from column \(column) stopped at \(textView.selectedRange.location)")
        }
    }

    func testTypingAfterMovingUpKeepsTheEmojiWhole() {
        let text = "\(family)\(family)\nab"
        let (textView, textInputView) = makeTextView(text)
        textView.selectedRange = NSRange(location: (text as NSString).length - 1, length: 0)
        textInputView.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(textView.selectedRange.location, 0)
        textView.insertText("x")
        XCTAssertEqual(textView.text, "x\(family)\(family)\nab")
    }
}
