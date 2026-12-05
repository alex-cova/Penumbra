import XCTest
@testable import Penumbra

final class DragAutoscrollTests: XCTestCase {
    func testInsideTheViewportDoesNotScroll() {
        XCTAssertEqual(DragAutoscroll.delta(pointerY: 150, minY: 100, maxY: 400), 0)
        XCTAssertEqual(DragAutoscroll.delta(pointerY: 100, minY: 100, maxY: 400), 0)
        XCTAssertEqual(DragAutoscroll.delta(pointerY: 400, minY: 100, maxY: 400), 0)
    }

    func testPastTheEdgeScrollsTowardThePointer() {
        XCTAssertLessThan(DragAutoscroll.delta(pointerY: 90, minY: 100, maxY: 400), 0)
        XCTAssertGreaterThan(DragAutoscroll.delta(pointerY: 410, minY: 100, maxY: 400), 0)
    }

    func testTheStepGrowsWithDistanceAndIsCapped() {
        let near = DragAutoscroll.delta(pointerY: 410, minY: 100, maxY: 400)
        let far = DragAutoscroll.delta(pointerY: 450, minY: 100, maxY: 400)
        XCTAssertGreaterThan(far, near)
        XCTAssertEqual(DragAutoscroll.delta(pointerY: 9_000, minY: 100, maxY: 400), DragAutoscroll.maximumStep)
        XCTAssertEqual(DragAutoscroll.delta(pointerY: -9_000, minY: 100, maxY: 400), -DragAutoscroll.maximumStep)
    }
}

@MainActor
final class DragAutoscrollSelectionTests: XCTestCase {
    func testATickBelowTheViewportScrollsAndExtendsTheSelection() {
        let text = (0 ..< 400).map { "line \($0)" }.joined(separator: "\n")
        let textView = makeFocusedTextView(text: text)
        textView.layoutIfNeeded()
        let input = textView.window!.firstResponder as! TextInputView
        input.isMouseSelecting = true
        input.selectionAnchor = 0
        textView.selectedRange = NSRange(location: 0, length: 0)
        let before = textView.contentOffset.y
        let below = CGPoint(x: 20, y: input.viewport.maxY + 60)
        input.dragAutoscrollTick(pointer: { below })
        XCTAssertGreaterThan(textView.contentOffset.y, before, "the view scrolled down")
        XCTAssertGreaterThan(textView.selectedRange.length, 0, "the selection grew from the anchor")
        input.isMouseSelecting = false
    }

    func testATickWithThePointerInsideDoesNothingAndStopsTheTimer() {
        let textView = makeFocusedTextView(text: "a\nb\nc")
        let input = textView.window!.firstResponder as! TextInputView
        input.isMouseSelecting = true
        let before = textView.contentOffset
        input.dragAutoscrollTick(pointer: { CGPoint(x: 5, y: input.viewport.midY) })
        XCTAssertEqual(textView.contentOffset, before)
        XCTAssertNil(input.dragAutoscrollTimer)
        input.isMouseSelecting = false
    }
}
