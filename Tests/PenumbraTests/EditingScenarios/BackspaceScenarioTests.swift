import AppKit
import XCTest
@testable import Penumbra

@MainActor
final class BackspaceScenarioTests: XCTestCase {
    private func spaces(_ view: TextView) { view.indentStrategy = .space(length: 4) }

    func testBackspaceInLeadingSpacesRemovesToThePreviousIndentStop() {
        assertScenario("a\n        |b", "a\n    |b", configure: spaces) { $0.deleteBackward() }
        assertScenario("a\n      |b", "a\n    |b", configure: spaces) { $0.deleteBackward() }
    }

    func testBackspaceAfterTextRemovesOneCharacter() {
        assertScenario("a   |", "a  |", configure: spaces) { $0.deleteBackward() }
    }

    func testBackspaceAfterATabRemovesTheTab() {
        assertScenario("a\n\t|b", "a\n|b") { $0.deleteBackward() }
    }

    func testEveryCaretUnindentsToItsOwnStop() {
        assertScenario("        |a\n      |b", "    |a\n    |b", configure: spaces) { $0.deleteBackward() }
    }

    func testAMultiCaretBackspaceAfterTextStaysOneCharacter() {
        assertScenario("a  |\nb  |", "a |\nb |", configure: spaces) { $0.deleteBackward() }
    }
}
