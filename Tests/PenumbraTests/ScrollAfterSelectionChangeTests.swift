import AppKit
@testable import Penumbra
import XCTest

/// A caret move reveals the caret on a later main-queue turn. A scroll made after the caret move
/// and before that turn is the newer request, so the reveal must not undo it.
@MainActor
final class ScrollAfterSelectionChangeTests: XCTestCase {
    private let text = (0 ..< 400).map { "line \($0) " + String(repeating: "word ", count: 60) }.joined(separator: "\n")

    private func makeTextView() -> TextView {
        let textView = makeFocusedTextView(text: text)
        textView.isLineWrappingEnabled = false
        textView.layoutIfNeeded()
        pumpMainRunLoop(for: 0.2)
        return textView
    }

    /// What a host does on a tab switch: install the state, then the caret, then the scroll position.
    func testARestoredScrollPositionSurvivesTheRestoredCaret() {
        let textView = makeTextView()
        defer { textView.window?.orderOut(nil) }
        textView.setState(TextViewState(text: text, theme: DefaultTheme()))
        textView.selectedRange = NSRange(location: 5, length: 0)
        textView.contentOffset = CGPoint(x: 0, y: 2_000)
        textView.layoutIfNeeded()
        pumpMainRunLoop(for: 0.2)
        XCTAssertEqual(textView.contentOffset.y, 2_000, accuracy: 0.5)
    }

    func testAHorizontalScrollAfterACaretMoveStays() {
        let textView = makeTextView()
        defer { textView.window?.orderOut(nil) }
        textView.selectedRange = NSRange(location: 5, length: 0)
        textView.contentOffset = CGPoint(x: 600, y: 0)
        pumpMainRunLoop(for: 0.2)
        XCTAssertEqual(textView.contentOffset.x, 600, accuracy: 0.5)
    }

    func testACaretMoveAfterAScrollStillRevealsTheCaret() {
        let textView = makeTextView()
        defer { textView.window?.orderOut(nil) }
        textView.contentOffset = CGPoint(x: 600, y: 2_000)
        textView.selectedRange = NSRange(location: 5, length: 0)
        pumpMainRunLoop(for: 0.2)
        XCTAssertLessThan(textView.contentOffset.y, 100)
        XCTAssertLessThan(textView.contentOffset.x, 100)
    }

    /// The first reveal scrolls; that must not cancel the second, newer one.
    func testTwoCaretMovesInOneTurnRevealTheLastCaret() {
        let textView = makeTextView()
        defer { textView.window?.orderOut(nil) }
        let last = (text as NSString).range(of: "line 300 ").location
        textView.selectedRange = NSRange(location: (text as NSString).range(of: "line 150 ").location, length: 0)
        textView.selectedRange = NSRange(location: last, length: 0)
        pumpMainRunLoop(for: 0.2)
        let caret = textView.caretRect(at: last)
        XCTAssertGreaterThanOrEqual(caret.minY, textView.contentOffset.y)
        XCTAssertLessThanOrEqual(caret.maxY, textView.contentOffset.y + textView.frame.height)
    }

    /// The primary caret keeps its place here, but the selection changed after the scroll.
    func testCollapsingSeveralCaretsAfterAScrollRevealsTheOneLeft() {
        let textView = makeTextView()
        defer { textView.window?.orderOut(nil) }
        let caret = NSRange(location: 5, length: 0)
        textView.selectedRanges = [caret, NSRange(location: 8, length: 0)]
        pumpMainRunLoop(for: 0.2)
        XCTAssertEqual(textView.selectedRange, caret, "the primary caret must be the one that stays")
        textView.contentOffset = CGPoint(x: 0, y: 2_000)
        pumpMainRunLoop(for: 0.1)
        textView.selectedRanges = [caret]
        pumpMainRunLoop(for: 0.2)
        XCTAssertLessThan(textView.contentOffset.y, 100)
    }

    /// Go to Line centers the line; typewriter scrolling then moves it to its own anchor.
    func testGoToLineStillEndsAtTheTypewriterAnchor() {
        let textView = makeTextView()
        defer { textView.window?.orderOut(nil) }
        textView.typewriterAnchorFraction = 0.2
        textView.isTypewriterScrollingEnabled = true
        pumpMainRunLoop(for: 0.2)
        XCTAssertTrue(textView.goToLine(200))
        pumpMainRunLoop(for: 0.4)
        let caretY = textView.caretRect(at: textView.selectedRange.location).midY - textView.contentOffset.y
        XCTAssertEqual(caretY / textView.frame.height, 0.2, accuracy: 0.05)
    }
}
