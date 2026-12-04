import XCTest
@testable import Penumbra

/// Page Up / Page Down move the caret by one viewport and scroll with it; with Shift they select.
@MainActor
final class PageMovementScenarioTests: XCTestCase {
    private let pageDown: UInt16 = 0x79
    private let pageUp: UInt16 = 0x74

    private func makeDocument() -> TextView {
        let text = (0 ..< 200).map { _ in "abcdefgh" }.joined(separator: "\n")
        return makeFocusedTextView(text: text)
    }

    private func line(of textView: TextView) -> Int {
        let caret = textView.selectedRange.location
        return (textView.text as NSString).substring(to: caret).filter { $0 == "\n" }.count
    }

    func testPageDownMovesTheCaretByAboutOneViewportAndScrolls() {
        let textView = makeDocument()
        textView.selectedRange = NSRange(location: 5, length: 0)
        send(keyEvent(keyCode: pageDown, characters: "\u{F72D}"), to: textView)
        let moved = line(of: textView)
        XCTAssertGreaterThan(moved, 5, "the caret must move a page, not a line")
        XCTAssertLessThan(moved, 40)
        XCTAssertGreaterThan(textView.contentOffset.y, 0, "the view scrolls with the caret")
        let lineStart = moved * 9 // every line is eight characters and a line break
        XCTAssertEqual(textView.selectedRange.location - lineStart, 5, "the column is kept")
    }

    func testPageUpReturnsToTheTop() {
        let textView = makeDocument()
        textView.selectedRange = NSRange(location: 5, length: 0)
        send(keyEvent(keyCode: pageDown, characters: "\u{F72D}"), to: textView)
        send(keyEvent(keyCode: pageUp, characters: "\u{F72C}"), to: textView)
        XCTAssertEqual(line(of: textView), 0)
        XCTAssertEqual(textView.contentOffset.y, 0, accuracy: 0.5)
    }

    func testPageDownAtTheLastPageEndsOnTheLastLine() {
        let textView = makeDocument()
        textView.selectedRange = NSRange(location: textView.text.utf16.count - 3, length: 0)
        send(keyEvent(keyCode: pageDown, characters: "\u{F72D}"), to: textView)
        XCTAssertEqual(line(of: textView), 199)
    }

    func testShiftPageDownExtendsTheSelection() {
        let textView = makeDocument()
        textView.selectedRange = NSRange(location: 5, length: 0)
        send(keyEvent(keyCode: pageDown, characters: "\u{F72D}", flags: .shift), to: textView)
        XCTAssertEqual(textView.selectedRange.location, 5)
        XCTAssertGreaterThan(textView.selectedRange.length, 9 * 5)
    }

    func testEveryCaretMovesAPage() {
        let textView = makeDocument()
        textView.selectedRanges = [NSRange(location: 2, length: 0), NSRange(location: 9 * 100 + 2, length: 0)]
        send(keyEvent(keyCode: pageDown, characters: "\u{F72D}"), to: textView)
        let carets = textView.selectedRanges.map(\.location).sorted()
        XCTAssertEqual(carets.count, 2)
        XCTAssertEqual(carets[0] % 9, 2, "each caret keeps its column")
        XCTAssertEqual(carets[1] % 9, 2)
        XCTAssertGreaterThan(carets[0], 9 * 5)
        XCTAssertGreaterThan(carets[1], 9 * 105)
    }
}
