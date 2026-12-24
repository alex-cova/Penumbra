import XCTest
@testable import Penumbra

/// Scenarios for audit items D10 (carets at line ends) and D11 (Tab with a selection).
/// Behaviour follows IntelliJ's "Add Carets to Line Ends" / Zed's "Split Selection Into Lines" for
/// the first, and IntelliJ/VS Code's Tab-indents-a-multi-line-selection for the second; see
/// docs/audit/text-editing/EDITING_BEHAVIOR_SPEC.md.
@MainActor
final class MultiCaretAndTabScenarioTests: XCTestCase {
    // MARK: D10

    func testCaretsAtLineEndsPutsACaretAtTheEndOfEveryLineTheSelectionTouches() {
        assertScenario("«one\ntwo\nth»ree", "one|\ntwo|\nth|ree") { $0.addCaretsToLineEnds() }
    }

    func testCaretsAtLineEndsKeepsAWholeLastLineAndSkipsTheLineAfterASelectionEndingAtALineStart() {
        assertScenario("«one\ntwo\n»three", "one|\ntwo|\nthree") { $0.addCaretsToLineEnds() }
    }

    func testCaretsAtLineStartsStillWorks() {
        assertScenario("«one\ntwo\nth»ree", "|one\n|two\n|three") { $0.addSelectionsOnEachLine() }
    }

    // MARK: D11

    func testTabIndentsEveryLineOfAMultiLineSelection() {
        assertScenario("«a\nb»", "\t«a\n\tb»",
                       configure: { $0.indentStrategy = .tab(length: 4) }) { textView in
            self.send(self.keyEvent(keyCode: TestKeyCode.tab, characters: "\t"), to: textView)
        }
    }

    func testShiftTabOutdentsEveryLineOfAMultiLineSelection() {
        assertScenario("\t«a\n\tb»", "«a\nb»",
                       configure: { $0.indentStrategy = .tab(length: 4) }) { textView in
            self.send(self.keyEvent(keyCode: TestKeyCode.tab, characters: "\u{19}", flags: .shift), to: textView)
        }
    }

    func testTabStillReplacesASelectionInsideOneLine() {
        let tabs: (TextView) -> Void = { $0.indentStrategy = .tab(length: 4) }
        assertScenario("a«bc»d", "a\t|d", configure: tabs) { textView in
            self.send(self.keyEvent(keyCode: TestKeyCode.tab, characters: "\t"), to: textView)
        }
    }

    func testTabInAFileIndentedWithSpacesFillsToTheNextStop() {
        let spaces: (TextView) -> Void = { $0.indentStrategy = .space(length: 4) }
        func tab(_ before: String, _ after: String, line: UInt = #line) {
            assertScenario(before, after, configure: spaces, line: line) { textView in
                self.send(self.keyEvent(keyCode: TestKeyCode.tab, characters: "\t"), to: textView)
            }
        }
        tab("|a", "    |a")
        tab("ab|", "ab  |")
        tab("abcd|", "abcd    |")
        tab("\ta|", "\ta   |")
        tab("a«bc»d", "a   |d")
        tab("a|\nabc|\n|", "a   |\nabc |\n    |")
    }
}
