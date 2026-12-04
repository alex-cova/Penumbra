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
}
