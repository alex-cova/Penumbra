import AppKit
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

/// Scenarios for the line and selection commands, each tagged with the documented IntelliJ IDEA or Zed command it follows.
/// The references are command names from their documentation, written from memory of it: neither editor was run, so a
/// scenario states what Umbra does and what that command is documented to do, not that the two were compared live.
/// Deliberate differences are marked `DIFFERS` and listed in EDITING_BEHAVIOR_SPEC.md.
@MainActor
final class DifferentialScenarioTests: XCTestCase {
    private func tab(_ view: TextView) { send(keyEvent(keyCode: TestKeyCode.tab, characters: "\t"), to: view) }
    private func backtab(_ view: TextView) { send(keyEvent(keyCode: TestKeyCode.tab, characters: "\u{19}", flags: .shift), to: view) }
    private func optionDelete(_ view: TextView) { send(keyEvent(keyCode: TestKeyCode.delete, flags: .option), to: view) }
    private func optionForwardDelete(_ view: TextView) { send(keyEvent(keyCode: TestKeyCode.forwardDelete, flags: .option), to: view) }

    private func spaces(_ view: TextView) { view.indentStrategy = .space(length: 4) }

    // MARK: Duplicate line — IntelliJ "Duplicate Line or Selection"; Zed `editor::DuplicateLineDown`

    func testDuplicateLineKeepsTheCaretColumnOnTheCopy() {
        assertScenario("a|b\nc", "ab\na|b\nc") { $0.duplicateSelectedLines() }
    }

    func testDuplicateAtTheLastLineWithoutALineBreak() {
        assertScenario("one|", "one\none|") { $0.duplicateSelectedLines() }
    }

    func testDuplicateASelectionOfSeveralLines() {
        assertScenario("«a\nb»\nc", "a\nb\n«a\nb»\nc") { $0.duplicateSelectedLines() }
    }

    func testDuplicateWithSeveralCaretsOnDifferentLines() {
        assertScenario("a|\nx\nb|", "a\na|\nx\nb\nb|") { $0.duplicateSelectedLines() }
    }

    // MARK: Delete line — IntelliJ "Delete Line"; Zed `editor::DeleteLine`

    func testDeleteLineRemovesTheWholeLineAndItsBreak() {
        assertScenario("a\nb|c\nd", "a\nd|") { $0.deleteSelectedLines() }
    }

    func testDeleteTheLastLineRemovesThePrecedingBreakToo() {
        assertScenario("a\nb|", "a|") { $0.deleteSelectedLines() }
    }

    func testDeleteSeveralSelectedLines() {
        assertScenario("«a\nb»\nc", "|c") { $0.deleteSelectedLines() }
    }

    func testDeleteLineWithCaretsOnTwoLines() {
        assertScenario("a|\nb\nc|\nd", "b|\nd|") { $0.deleteSelectedLines() }
    }

    // MARK: Join lines — IntelliJ "Join Lines" (⌃⇧J); Zed `editor::JoinLines`

    func testJoinLinesReplacesTheBreakAndLeadingWhitespaceWithOneSpace() {
        assertScenario("a|\n    b", "a| b") { _ = $0.perform(.joinLines) }
    }

    func testJoinASelectionOfThreeLines() {
        assertScenario("«a\nb\nc»", "a b| c") { _ = $0.perform(.joinLines) }
    }

    func testJoinOnTheLastLineDoesNothing() {
        assertScenario("a\nb|", "a\nb|") { _ = $0.perform(.joinLines) }
    }

    // MARK: Move line — IntelliJ "Move Line Up/Down" (⌥⇧↑/↓); Zed `editor::MoveLineUp/Down`

    func testMoveLineDownKeepsTheCaretInTheLine() {
        assertScenario("a|\nb\nc", "b\na|\nc") { $0.moveSelectedLinesDown() }
    }

    func testMoveLineUpKeepsTheCaretInTheLine() {
        assertScenario("a\nb|\nc", "b|\na\nc") { $0.moveSelectedLinesUp() }
    }

    func testMoveTheFirstLineUpDoesNothing() {
        assertScenario("a|\nb", "a|\nb") { $0.moveSelectedLinesUp() }
    }

    func testMoveTheLastLineDownDoesNothing() {
        assertScenario("a\nb|", "a\nb|") { $0.moveSelectedLinesDown() }
    }

    func testMoveASelectedBlockDown() {
        assertScenario("«a\nb»\nc", "c\n«a\nb»") { $0.moveSelectedLinesDown() }
    }

    // MARK: Insert line — IntelliJ "Start New Line" (⇧⏎) / "Start New Line Before Current" (⌃⌥⏎); Zed `editor::NewlineBelow/Above`

    func testInsertLineBelowStartsAnIndentedLineAndPlacesTheCaretThere() {
        assertScenario("    a|b\nc", "    ab\n    |\nc", configure: spaces) { $0.insertLineBelow() }
    }

    func testInsertLineAboveKeepsTheIndent() {
        assertScenario("    a|b", "    |\n    ab", configure: spaces) { $0.insertLineAbove() }
    }

    // MARK: Select line — IntelliJ "Extend Selection" on a line start; Sublime/Zed `editor::SelectLine`

    func testSelectLineSelectsTheLineWithItsBreak() {
        assertScenario("a\nb|c\nd", "a\n«bc\n»d") { $0.selectLines() }
    }

    func testSelectLinesCoversEveryLineTouchedByTheSelection() {
        assertScenario("a«b\nc»d\ne", "«ab\ncd\n»e") { $0.selectLines() }
    }

    // MARK: Toggle case — IntelliJ "Toggle Case" (⌘⇧U); Zed `editor::ConvertToUpperCase` family

    func testToggleCaseUppercasesALowercaseSelection() {
        assertScenario("«abc» def", "«ABC» def") { $0.toggleCase() }
    }

    func testToggleCaseLowercasesAnUppercaseSelection() {
        assertScenario("«ABC» def", "«Abc» def") { $0.toggleCase() }
    }

    func testToggleCaseOnAMixedSelectionUppercasesIt() {
        assertScenario("«aBc»", "«ABC»") { $0.toggleCase() }
    }

    // MARK: Indent / outdent — IntelliJ Tab / ⇧Tab on a selection; Zed `editor::Tab` / `editor::Backtab`

    func testIndentSeveralLinesWithSpaces() {
        assertScenario("«a\nb»", "    «a\n    b»", configure: spaces) { self.tab($0) }
    }

    func testOutdentSeveralLines() {
        assertScenario("    «a\n    b»", "«a\nb»", configure: spaces) { self.backtab($0) }
    }

    func testOutdentAPartiallyIndentedLineRemovesWhatIsThere() {
        assertScenario("  «a»", "«a»", configure: spaces) { self.backtab($0) }
    }

    func testOutdentAnUnindentedLineDoesNothing() {
        assertScenario("«a»", "«a»", configure: spaces) { self.backtab($0) }
    }

    // MARK: Typing — IntelliJ smart keys; Zed auto-close brackets

    func testTypingAnOpeningBracketOverASelectionSurroundsIt() {
        assertScenario("«abc»", "(«abc»)", configure: pairs) { $0.insertText("(") }
    }

    func testTypingTheClosingBracketOverAnExistingOneSkipsIt() {
        assertScenario("(a|)", "(a)|", configure: pairs) { $0.insertText(")") }
    }

    func testTypingAnOpeningBracketAddsTheClosingOne() {
        assertScenario("|", "(|)", configure: pairs) { $0.insertText("(") }
    }

    func testBackspaceBetweenAnEmptyPairDeletesBoth() {
        assertScenario("(|)", "|", configure: pairs) { $0.deleteBackward() }
    }

    func testTypingAQuoteAddsTheClosingQuote() {
        assertScenario("x = |", "x = \"|\"", configure: pairs) { $0.insertText("\"") }
    }

    private func pairs(_ view: TextView) {
        view.characterPairs = [
            BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket),
            BasicCharacterPair(leading: "\"", trailing: "\"", kind: .quote),
        ]
        view.characterPairTrailingComponentDeletionMode = .immediatelyFollowingLeadingComponent
    }

    // MARK: Multi-caret typing — IntelliJ "Add Selection for Next Occurrence"; Zed multi-cursor

    func testTypingAtEveryCaretInsertsEverywhere() {
        assertScenario("|a\n|b\n|c", "x|a\nx|b\nx|c") { $0.insertText("x") }
    }

    func testBackspaceAtEveryCaret() {
        assertScenario("ab|\ncd|", "a|\nc|") { $0.deleteBackward() }
    }

    func testTypingOverSeveralSelectionsReplacesEach() {
        assertScenario("«a»b«c»", "x|bx|") { $0.insertText("x") }
    }

    func testNewlineAtEveryCaretKeepsEachLinesIndent() {
        assertScenario("  a|\n    b|", "  a\n  |\n    b\n    |", configure: spaces) { $0.insertText("\n") }
    }

    // MARK: Word movement and deletion — IntelliJ "Delete to Word Start"; Zed `editor::DeleteToPreviousWordStart`

    func testDeleteToPreviousWordStart() {
        assertScenario("one two|", "one |") { self.optionDelete($0) }
    }

    func testDeleteToNextWordEnd() {
        assertScenario("|one two", "| two") { self.optionForwardDelete($0) }
    }

    // MARK: Unicode — grapheme-aware editing in both editors

    func testBackspaceRemovesAWholeEmojiFamily() {
        assertScenario("a👨‍👩‍👧|b", "a|b") { $0.deleteBackward() }
    }

    func testBackspaceRemovesACombiningSequenceAsOne() {
        assertScenario("ae\u{301}|", "a|") { $0.deleteBackward() }
    }

    func testTypingBetweenSurrogatePairsKeepsThemIntact() {
        assertScenario("😀|😀", "😀x|😀") { $0.insertText("x") }
    }

    func testDuplicateALineWithEmoji() {
        assertScenario("😀|a", "😀a\n😀|a") { $0.duplicateSelectedLines() }
    }

    func testCRLFDocumentsKeepTheirLineEndingOnDuplicate() {
        assertScenario("a|\r\nb", "a\r\na|\r\nb") { $0.duplicateSelectedLines() }
    }

    // MARK: Undo as one step — both editors group a command into one undo entry

    func testSortThenUndoRestoresTheOrderAndSelection() {
        assertScenario("«c\nb\na»", "«a\nb\nc»") { $0.sortSelectedLinesAscending() }
    }

    func testToggleCommentOnSeveralLinesIsOneStep() {
        assertScenario("«a\nb»", "// «a\n// b»", configure: comment) { $0.toggleComment() }
    }

    private func comment(_ view: TextView) {
        let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        view.setState(TextViewState(text: view.text, theme: DefaultTheme(), language: language))
    }
}
