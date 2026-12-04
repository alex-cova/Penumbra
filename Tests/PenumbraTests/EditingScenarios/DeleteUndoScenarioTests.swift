import XCTest
@testable import Penumbra

/// Undo after Delete must put back the selection that existed before it: a caret stays a caret,
/// a selection stays that selection (found by `EditingFuzzTests`, seed 7).
@MainActor
final class DeleteUndoScenarioTests: XCTestCase {
    func testUndoOfDeletingAOneCharacterSelectionRestoresTheSelection() {
        assertScenario("«a»bc", "|bc") { $0.deleteBackward() }
    }

    func testUndoOfBackspaceOverAMultiUnitClusterRestoresTheCaret() {
        assertScenario("x😀|y", "x|y") { $0.deleteBackward() }
        assertScenario("e\u{301}|", "|") { $0.deleteBackward() }
        assertScenario("a👨‍👩‍👧|", "a|") { $0.deleteBackward() }
    }

    func testUndoOfBackspaceOverOneUnitRestoresTheCaret() {
        assertScenario("ab|c", "a|c") { $0.deleteBackward() }
    }

    func testUndoOfDeletingALongerSelectionRestoresIt() {
        assertScenario("a«bc»d", "a|d") { $0.deleteBackward() }
    }
}
