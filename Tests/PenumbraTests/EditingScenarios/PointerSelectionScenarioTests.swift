import AppKit
import XCTest
@testable import Penumbra

/// Mouse and column selection through real `mouseDown` / `mouseDragged` / `mouseUp` events.
@MainActor
final class PointerSelectionScenarioTests: XCTestCase {
    private func input(_ textView: TextView) -> TextInputView { textView.window!.firstResponder as! TextInputView }

    private func point(_ location: Int, in textView: TextView) -> CGPoint {
        let rect = input(textView).caretRect(at: location)
        return CGPoint(x: rect.minX + 1, y: rect.midY)
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, in textView: TextView,
                       clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        let view = input(textView)
        let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags, timestamp: 0,
                                       windowNumber: textView.window!.windowNumber, context: nil, eventNumber: 0,
                                       clickCount: clicks, pressure: 1)!
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        default: view.mouseUp(with: event)
        }
    }

    private func drag(from start: Int, to end: Int, in textView: TextView, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        mouse(.leftMouseDown, point(start, in: textView), in: textView, clicks: clicks, flags: flags)
        mouse(.leftMouseDragged, point(end, in: textView), in: textView, clicks: clicks, flags: flags)
        mouse(.leftMouseUp, point(end, in: textView), in: textView, clicks: clicks, flags: flags)
    }

    // MARK: - Word and paragraph drags

    func testADragAfterADoubleClickSelectsWholeWordsBothWays() {
        let textView = makeFocusedTextView(text: "one two three four")
        drag(from: 5, to: 10, in: textView, clicks: 2)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 9), "two three")
        drag(from: 5, to: 1, in: textView, clicks: 2)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 7), "one two")
        send(keyEvent(keyCode: TestKeyCode.rightArrow, flags: [.shift]), to: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: 6), "the head is at the start")
    }

    func testADragInsideTheDoubleClickedWordKeepsIt() {
        let textView = makeFocusedTextView(text: "one two three")
        drag(from: 5, to: 6, in: textView, clicks: 2)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 3))
    }

    func testShiftClickAfterADoubleClickKeepsTheWordAndGoesOnByWords() {
        let textView = makeFocusedTextView(text: "one two three four")
        func click(_ location: Int, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
            mouse(.leftMouseDown, point(location, in: textView), in: textView, clicks: clicks, flags: flags)
            mouse(.leftMouseUp, point(location, in: textView), in: textView, clicks: clicks, flags: flags)
        }
        click(5, clicks: 2)
        click(1, flags: .shift)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 7), "one two")
        click(9, flags: .shift)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 9), "two three")
        textView.selectedRange = NSRange(location: 4, length: 4)
        click(9, flags: .shift)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 5), "another selection is extended by character")
    }

    func testADragAfterATripleClickSelectsWholeLines() {
        let textView = makeFocusedTextView(text: "aaa\nbbb\nccc\nddd")
        drag(from: 5, to: 9, in: textView, clicks: 3)
        XCTAssertTrue(NSLocationInRange(4, textView.selectedRange) && NSLocationInRange(10, textView.selectedRange), "\(textView.selectedRange)")
        XCTAssertEqual(textView.selectedRange.location, 4)
        drag(from: 5, to: 1, in: textView, clicks: 3)
        XCTAssertEqual(textView.selectedRange.location, 0)
        XCTAssertGreaterThanOrEqual(textView.selectedRange.upperBound, 7)
    }

    func testAPlainDragIsStillByCharacter() {
        let textView = makeFocusedTextView(text: "one two three")
        drag(from: 1, to: 6, in: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: 5))
    }

    // MARK: - Undo steps

    /// AppKit hit tests on its own schedule, whenever it needs to know what is under the pointer.
    func testThePointerOverTheEditorDoesNotSplitAnUndoStep() {
        let textView = makeFocusedTextView(text: "")
        textView.insertText("a")
        XCTAssertNotNil(textView.window?.contentView?.hitTest(NSPoint(x: 100, y: 100)))
        textView.insertText("b")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "")
    }

    func testAClickEndsTheTypingStep() {
        let textView = makeFocusedTextView(text: "")
        textView.insertText("a")
        drag(from: 1, to: 1, in: textView)
        textView.insertText("b")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "a")
    }

    // MARK: - Option-click

    func testOptionClickAddsACaretAndASecondClickRemovesIt() {
        let textView = makeFocusedTextView(text: "aaa\nbbb")
        textView.selectedRange = NSRange(location: 1, length: 0)
        func optionClick(_ location: Int) {
            mouse(.leftMouseDown, point(location, in: textView), in: textView, flags: .option)
            mouse(.leftMouseUp, point(location, in: textView), in: textView, flags: .option)
        }
        optionClick(5)
        XCTAssertEqual(textView.selectedRanges.map(\.location), [1, 5])
        optionClick(5)
        XCTAssertEqual(textView.selectedRanges.map(\.location), [1])
        optionClick(1)
        XCTAssertEqual(textView.selectedRanges.map(\.location), [1], "the only caret stays")
    }

    // MARK: - Columns

    func testAColumnDragInEveryDirectionSelectsTheSameTextAndKeepsItsHead() {
        let text = "abcdef\nabcdef\nabcdef"
        let ranges = [NSRange(location: 1, length: 3), NSRange(location: 8, length: 3), NSRange(location: 15, length: 3)]
        // from, to, head on the left, primary row
        for (from, to, reversed, primary) in [(1, 18, false, 2), (18, 1, true, 0), (4, 15, true, 2), (15, 4, false, 0)] {
            let textView = makeFocusedTextView(text: text)
            drag(from: from, to: to, in: textView, flags: .option)
            XCTAssertEqual(textView.selectedRanges, ranges, "\(from) to \(to)")
            let current = input(textView).multiSelectionController.current
            XCTAssertEqual(current.reversed, Array(repeating: reversed, count: 3), "\(from) to \(to)")
            XCTAssertEqual(current.primaryIndex, primary, "\(from) to \(to)")
            XCTAssertEqual(textView.text, text, "selecting changes no text")
        }
    }

    func testAColumnOverTabsFollowsTheScreenNotTheCharacterCount() {
        let textView = makeFocusedTextView(text: "\tab\n        ab")
        let tabEnd = input(textView).caretRect(at: 1).minX
        let location = input(textView).characterIndex(at: CGPoint(x: tabEnd, y: input(textView).caretRect(at: 4).midY))!
        drag(from: 0, to: location, in: textView, flags: .option)
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 0, length: 1), NSRange(location: 4, length: location - 4)])
    }

    func testAColumnOverAWrappedLineTakesOneRangePerLine() {
        let long = String(repeating: "word ", count: 40)
        let textView = makeFocusedTextView(text: "abcdef\n\(long)\nabcdef")
        let last = 7 + long.count + 1
        XCTAssertGreaterThan(input(textView).caretRect(at: last).minY, input(textView).caretRect(at: 7).minY * 3, "the line wraps")
        drag(from: 0, to: last + 3, in: textView, flags: .option)
        XCTAssertEqual(textView.selectedRanges.map(\.location), [0, 7, last])
    }

    func testAColumnEditLeavesFoldedLinesAlone() async throws {
        let text = "aaaa {\n    b1\n    b2\n}\ncccc\ndddd"
        let textView = makeFocusedTextView(text: text)
        textView.isLineFoldingEnabled = true
        for _ in 0 ..< 200 where textView.foldRegionStates.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        let header = try XCTUnwrap(textView.foldRegionStates.first?.headerRow)
        textView.setFoldRegionStates([header: true])
        textView.layoutIfNeeded()
        let view = input(textView)
        XCTAssertTrue(view.foldingModel.isLineHidden(view.lineManager.lineID(atRow: 1)), "the body is folded")
        let last = (text as NSString).range(of: "dddd").location
        view.beginBlockSelection(at: point(0, in: textView))
        view.extendBlockSelection(to: point(last + 2, in: textView))
        let visibleRows = (0 ..< view.lineManager.lineCount).filter { !view.foldingModel.isLineHidden(view.lineManager.lineID(atRow: $0)) }
        XCTAssertEqual(textView.selectedRanges.count, visibleRows.count, "one range per visible line: \(textView.selectedRanges)")
        for range in textView.selectedRanges {
            let row = try XCTUnwrap(view.lineManager.row(containingCharacterAt: range.location))
            XCTAssertFalse(view.foldingModel.isLineHidden(view.lineManager.lineID(atRow: row)), "row \(row)")
        }
        textView.deleteBackward()
        XCTAssertTrue(textView.text.contains("    b1\n    b2\n"), textView.text)
        XCTAssertEqual(textView.text.components(separatedBy: "\n").first, "aa {", "the header loses its own column only")
        XCTAssertTrue(textView.text.hasSuffix("cc\ndd"), textView.text)
    }

    func testGrowingAColumnPastTheEndOfAShortRowStops() {
        let textView = makeFocusedTextView(text: "ab\nabcdef")
        textView.selectedRange = NSRange(location: 1, length: 0)
        for _ in 0 ..< 3 { send(keyEvent(keyCode: TestKeyCode.rightArrow, flags: [.control, .shift]), to: textView) }
        XCTAssertEqual(textView.selectedRanges, [NSRange(location: 1, length: 1)])
    }

    // MARK: - Shift-click

    func testShiftClickExtendsFromWhereTypingLeftTheCaret() {
        let textView = makeFocusedTextView(text: "one two three")
        mouse(.leftMouseDown, point(0, in: textView), in: textView)
        mouse(.leftMouseUp, point(0, in: textView), in: textView)
        textView.insertText("abc")
        mouse(.leftMouseDown, point(6, in: textView), in: textView, flags: .shift)
        mouse(.leftMouseUp, point(6, in: textView), in: textView, flags: .shift)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 3, length: 3))
    }

    func testShiftClickExtendsFromAProgrammaticCaretAndCanReverse() {
        let textView = makeFocusedTextView(text: "one two three")
        textView.selectedRange = NSRange(location: 5, length: 0)
        let clicks = [
            (8, NSRange(location: 5, length: 3)), (2, NSRange(location: 2, length: 3)), (10, NSRange(location: 5, length: 5))
        ]
        for (target, expected) in clicks {
            mouse(.leftMouseDown, point(target, in: textView), in: textView, flags: .shift)
            mouse(.leftMouseUp, point(target, in: textView), in: textView, flags: .shift)
            XCTAssertEqual(textView.selectedRange, expected, "shift-click at \(target)")
        }
    }

    func testAShiftClickToTheLeftKeepsItsHeadForTheKeyboard() {
        let textView = makeFocusedTextView(text: "one two three")
        textView.selectedRange = NSRange(location: 5, length: 0)
        mouse(.leftMouseDown, point(2, in: textView), in: textView, flags: .shift)
        mouse(.leftMouseUp, point(2, in: textView), in: textView, flags: .shift)
        send(keyEvent(keyCode: TestKeyCode.leftArrow, flags: [.shift]), to: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 1, length: 4))
    }

    // MARK: - Autoscroll

    func testATickPastTheTrailingEdgeScrollsSideways() {
        let textView = makeFocusedTextView(text: String(repeating: "x", count: 400))
        textView.isLineWrappingEnabled = false
        textView.layoutIfNeeded()
        let view = input(textView)
        view.isMouseSelecting = true
        defer { view.isMouseSelecting = false }
        view.selectionAnchor = 0
        view.dragAutoscrollTick(pointer: { CGPoint(x: view.viewport.maxX + 50, y: 8) })
        XCTAssertGreaterThan(textView.contentOffset.x, 0)
        XCTAssertGreaterThan(textView.selectedRange.length, 0)
        let scrolled = textView.contentOffset.x
        view.dragAutoscrollTick(pointer: { CGPoint(x: view.viewport.minX - 50, y: 8) })
        XCTAssertLessThan(textView.contentOffset.x, scrolled)
    }
}

/// What several copied selections become when pasted.
@MainActor
final class ClipboardPiecesScenarioTests: XCTestCase {
    private var backup: String?
    override func setUp() async throws { backup = NSPasteboard.general.string(forType: .string) }
    override func tearDown() async throws { EditorPasteboard.general.string = backup }

    private func input(_ textView: TextView) -> TextInputView { textView.window!.firstResponder as! TextInputView }

    private func paste(copying ranges: [NSRange], of text: String, into target: String, at carets: [Int]) -> TextView {
        let source = makeFocusedTextView(text: text)
        source.selectedRanges = ranges
        input(source).copy(nil)
        let textView = makeFocusedTextView(text: target)
        textView.selectedRanges = carets.map { NSRange(location: $0, length: 0) }
        input(textView).paste(nil)
        return textView
    }

    func testAPieceWithALineBreakGoesToItsOwnCaret() {
        let ranges = [NSRange(location: 0, length: 3), NSRange(location: 4, length: 1)] // "a\nb", "c"
        let textView = paste(copying: ranges, of: "a\nb c", into: "1 2", at: [1, 3])
        XCTAssertEqual(textView.text, "1a\nb 2c")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "1 2")
        XCTAssertEqual(textView.selectedRanges.map(\.location), [1, 3])
    }

    func testAnotherNumberOfCaretsGetsEverythingEach() {
        let ranges = [NSRange(location: 0, length: 1), NSRange(location: 2, length: 1)]
        XCTAssertEqual(paste(copying: ranges, of: "a b", into: "12", at: [2]).text, "12a\nb")
        XCTAssertEqual(paste(copying: ranges, of: "a b", into: "1 2 3", at: [1, 3, 5]).text, "1a\nb 2a\nb 3a\nb")
    }

    func testLinesCopiedWithSeveralCaretsGoBackOnePerCaret() {
        let carets = [NSRange(location: 0, length: 0), NSRange(location: 2, length: 0)]
        XCTAssertEqual(paste(copying: carets, of: "a\nb", into: "1\n2", at: [0, 2]).text, "a\n1\nb\n2")
    }

    func testPiecesThatDoNotAddUpAreIgnored() {
        EditorPasteboard.general.setPieces(["a", "b"], separator: "\n")
        XCTAssertEqual(EditorPasteboard.general.pieces, ["a", "b"])
        NSPasteboard.general.setString("1,9,9", forType: EditorPasteboard.piecesType)
        XCTAssertNil(EditorPasteboard.general.pieces)
        EditorPasteboard.general.string = "a\nb"
        XCTAssertNil(EditorPasteboard.general.pieces, "a plain copy clears them")
    }
}
