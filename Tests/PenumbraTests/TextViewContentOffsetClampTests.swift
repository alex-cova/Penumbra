import XCTest
import AppKit
@testable import Penumbra

/// A restored session hands the text view its selection before the window has its final height.
/// The caret reveal that follows must not leave the offset past the end once the view grows, or a
/// short file opens blank until the first scroll.
@MainActor
final class TextViewContentOffsetClampTests: XCTestCase {
    func testDirectOffsetNotifiesOnceAndExternalClipMovementStillNotifies() throws {
        let scroll = EditorScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        scroll.contentSize = CGSize(width: 400, height: 2000)
        let clip = try XCTUnwrap(scroll.subviews.compactMap { $0 as? NSClipView }.first)
        var offsets: [CGPoint] = []
        scroll.onDidScroll = { [weak scroll] in
            if let scroll { offsets.append(scroll.visibleContentOffset) }
        }
        let first = CGPoint(x: 0, y: 40)
        scroll.contentOffset = first
        scroll.contentOffset = first
        XCTAssertEqual(offsets, [first])
        let second = CGPoint(x: 0, y: 80)
        clip.scroll(to: second)
        XCTAssertEqual(offsets, [first, second])
    }

    private func drainMainQueue() {
        for _ in 0..<5 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func makeTextView(text: String, height: CGFloat) -> TextView {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: height))
        textView.theme = DefaultTheme()
        // The default bottom padding gives even a short file a small scroll range; the clamp is what is tested here.
        textView.bottomScrollPadding = 0
        textView.text = text
        textView.layoutSubtreeIfNeeded()
        drainMainQueue()
        return textView
    }

    private func grow(_ textView: TextView, toHeight height: CGFloat) {
        textView.frame.size.height = height
        textView.layoutSubtreeIfNeeded()
        drainMainQueue()
    }

    func testCaretRevealedWhileShortIsPulledBackOnceTheViewGrows() {
        let text = (1...26).map { "line \($0)" }.joined(separator: "\n") + "\n"
        for initialHeight: CGFloat in [0, 20] {
            let textView = makeTextView(text: text, height: initialHeight)
            textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            textView.setNeedsLayout()
            textView.layoutSubtreeIfNeeded()
            drainMainQueue()
            XCTAssertGreaterThan(textView.contentOffset.y, 400, "precondition: the reveal scrolled the last line to the top")
            grow(textView, toHeight: 600)
            XCTAssertLessThanOrEqual(textView.contentOffset.y, textView.maximumContentOffset.y + 0.5)
            XCTAssertEqual(textView.contentOffset.y, textView.minimumContentOffset.y, accuracy: 0.5)
        }
    }

    func testRestoredOffsetInsideALongDocumentSurvivesTheViewGrowing() {
        let text = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let textView = makeTextView(text: text, height: 0)
        textView.contentOffset = CGPoint(x: 0, y: 2000)
        grow(textView, toHeight: 300)
        XCTAssertEqual(textView.contentOffset.y, 2000, accuracy: 0.5)
    }
}
