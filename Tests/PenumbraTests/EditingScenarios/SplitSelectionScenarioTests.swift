import XCTest
@testable import Penumbra

/// Split Selection into Lines: one selection per line, each covering the part of its line that was selected.
/// Unlike carets at line ends, the text stays selected. A line the selection only reaches at its start is skipped.
@MainActor
final class SplitSelectionScenarioTests: XCTestCase {
    func testEachLineKeepsItsSelectedText() {
        assertScenario("«ab\ncd\nef»", "«ab»\n«cd»\n«ef»") { $0.splitSelectionIntoLines() }
    }

    func testPartialFirstAndLastLines() {
        assertScenario("a«b\ncd\ne»f", "a«b»\n«cd»\n«e»f") { $0.splitSelectionIntoLines() }
    }

    func testAnEmptyInteriorLineBecomesACaret() {
        assertScenario("«ab\n\ncd»", "«ab»\n|\n«cd»") { $0.splitSelectionIntoLines() }
    }

    func testASelectionEndingAtALineStartDoesNotTouchThatLine() {
        assertScenario("«ab\ncd\n»ef", "«ab»\n«cd»\nef") { $0.splitSelectionIntoLines() }
    }

    func testASingleLineSelectionIsUnchanged() {
        assertScenario("a«bc»d", "a«bc»d") { $0.splitSelectionIntoLines() }
    }

    func testTypingAfterwardsEditsEveryLine() {
        // Undo returns to the selections that existed before the typing (the split ones), so the scenario's own
        // "undo gives the initial state" check does not apply; the round trip is covered by the scenarios above.
        assertScenario("«ab\ncd»", "X|\nX|", checkUndo: false) { textView in
            textView.splitSelectionIntoLines()
            textView.insertText("X")
        }
    }
}
