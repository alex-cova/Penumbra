import XCTest
@testable import Penumbra

/// Goal column: ↑/↓ remember the column the caret had before the first vertical move and return to it
/// when a line is long enough, as IntelliJ, Zed and every text editor do. Horizontal moves, edits and
/// clicks reset it.
@MainActor
final class VerticalMovementScenarioTests: XCTestCase {
    private func press(_ keyCode: UInt16, in textView: TextView, flags: NSEvent.ModifierFlags = []) {
        send(keyEvent(keyCode: keyCode, flags: flags), to: textView)
    }

    func testDownThroughAShortLineReturnsToTheOriginalColumn() {
        assertScenario("abc|def\n\nabcdef", "abcdef\n\nabc|def") { textView in
            self.press(TestKeyCode.downArrow, in: textView)
            self.press(TestKeyCode.downArrow, in: textView)
        }
    }

    func testUpThroughAShortLineReturnsToTheOriginalColumn() {
        assertScenario("abcdef\nab\nabc|def", "abc|def\nab\nabcdef") { textView in
            self.press(TestKeyCode.upArrow, in: textView)
            self.press(TestKeyCode.upArrow, in: textView)
        }
    }

    func testTheColumnOfAShortLineIsUsedUntilALongerLineAppears() {
        assertScenario("abcdef|\nab\nabcdefgh", "abcdef\nab\nabcdef|gh") { textView in
            self.press(TestKeyCode.downArrow, in: textView)
            self.press(TestKeyCode.downArrow, in: textView)
        }
    }

    func testAHorizontalMoveResetsTheGoalColumn() {
        assertScenario("abc|def\nabcdef\n\nabcdef", "abcdef\nabcdef\n\nab|cdef") { textView in
            self.press(TestKeyCode.downArrow, in: textView) // column 3
            self.press(TestKeyCode.leftArrow, in: textView) // column 2: the goal is now 2, not 3
            self.press(TestKeyCode.downArrow, in: textView) // the empty line
            self.press(TestKeyCode.downArrow, in: textView)
        }
    }

    func testMovingSidewaysAndBackResetsTheGoalColumn() {
        let detours: [[(UInt16, NSEvent.ModifierFlags)]] = [
            [(TestKeyCode.leftArrow, []), (TestKeyCode.rightArrow, [])],
            [(TestKeyCode.leftArrow, .command), (TestKeyCode.rightArrow, .command)]
        ]
        for detour in detours {
            assertScenario("abcde|f\nab\nabcdef", "abcdef\nab\nab|cdef") { textView in
                self.press(TestKeyCode.downArrow, in: textView)
                for (key, flags) in detour { self.press(key, in: textView, flags: flags) }
                self.press(TestKeyCode.downArrow, in: textView)
            }
        }
    }

    func testShiftDownKeepsTheGoalColumn() {
        assertScenario("abc|def\n\nabcdef", "abc«def\n\nabc»def") { textView in
            self.press(TestKeyCode.downArrow, in: textView, flags: .shift)
            self.press(TestKeyCode.downArrow, in: textView, flags: .shift)
        }
    }

    func testEveryCaretKeepsItsOwnGoalColumn() {
        assertScenario("ab|cd\n\nabcd\nabcd|\n\nabcd", "abcd\n\nab|cd\nabcd\n\nabcd|") { textView in
            self.press(TestKeyCode.downArrow, in: textView)
            self.press(TestKeyCode.downArrow, in: textView)
        }
    }

    /// The caret keeps its place on screen, so a tab counts for its width, not for one character.
    func testMovesFollowTheScreenAcrossTabsAndWideCharacters() {
        for (text, start) in [("\tabc\nxxxxxxxxxxxxxxxxxxxx", 3), ("中文中文x\nabcdefghijklmnop", 3), ("ab😀😀cd\nabcdefghijklmnop", 6)] {
            let textView = makeFocusedTextView(text: text)
            textView.selectedRange = NSRange(location: start, length: 0)
            let x = textView.caretRect(at: start).minX
            press(TestKeyCode.downArrow, in: textView)
            let below = textView.selectedRange.location
            let error = abs(textView.caretRect(at: below).minX - x)
            for neighbour in [below - 1, below + 1] where neighbour <= (text as NSString).length {
                XCTAssertLessThanOrEqual(error, abs(textView.caretRect(at: neighbour).minX - x) + 0.01, "\(text.debugDescription)")
            }
            press(TestKeyCode.upArrow, in: textView)
            XCTAssertEqual(textView.selectedRange.location, start, "back where it began, \(text.debugDescription)")
        }
    }

    func testMovesThroughAWrappedLineVisitEveryVisualRowOnce() {
        let long = String(repeating: "word ", count: 40)
        let textView = makeFocusedTextView(text: "abcdef\n\(long)\nabcdef")
        textView.selectedRange = NSRange(location: 4, length: 0)
        let x = textView.caretRect(at: 4).minX
        var lastY = textView.caretRect(at: 4).minY
        while textView.selectedRange.location < 7 + long.count + 1 {
            press(TestKeyCode.downArrow, in: textView)
            let rect = textView.caretRect(at: textView.selectedRange.location)
            XCTAssertGreaterThan(rect.minY, lastY)
            guard rect.minY > lastY else { return }
            XCTAssertEqual(rect.minX, x, accuracy: 12)
            lastY = rect.minY
        }
        XCTAssertEqual(textView.selectedRange.location, 7 + long.count + 1 + 4)
    }

    func testAddingCaretsThroughAShortLineKeepsTheColumn() {
        let textView = makeFocusedTextView(text: "abcdef\nab\nabcdef")
        textView.selectedRange = NSRange(location: 5, length: 0)
        textView.addCaretBelow()
        textView.addCaretBelow()
        XCTAssertEqual(textView.selectedRanges.map(\.location), [5, 9, 15])
    }

    func testUpAndDownFromASelectionGoToTheNextLine() {
        assertScenario("abcd\na«bc»d\nabcd", "abcd\nabcd\nabc|d") { self.press(TestKeyCode.downArrow, in: $0) }
        assertScenario("abcd\na«bc»d\nabcd", "a|bcd\nabcd\nabcd") { self.press(TestKeyCode.upArrow, in: $0) }
        assertScenario("«a»b\n«a»b\nab", "ab\na|b\na|b") { self.press(TestKeyCode.downArrow, in: $0) }
        assertScenario("a«bc»d", "abc|d") { self.press(TestKeyCode.rightArrow, in: $0) }
    }
}
