import AppKit
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

/// Enter continuing `//` comments and Markdown lists and quotes (IntelliJ and Zed both do this).
@MainActor
final class EnterContinuationScenarioTests: XCTestCase {
    private func commentLanguage(_ prefix: String = "//") -> (TextView) -> Void {
        { view in
            let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: prefix, blockCommentDelimiters: .cStyle)
            view.setState(TextViewState(text: view.text, theme: DefaultTheme(), language: language))
            view.continuesLineCommentsOnEnter = true
        }
    }

    private func markdown(_ view: TextView) { view.continuesMarkdownListsOnEnter = true }

    private func enter(_ view: TextView) { view.insertText("\n") }

    // MARK: Line comments

    func testContinuesALineComment() {
        assertScenario("// one|", "// one\n// |", configure: commentLanguage()) { self.enter($0) }
    }

    func testKeepsIndentationAndSpacing() {
        assertScenario("  //   note|", "  //   note\n  //   |", configure: commentLanguage()) { self.enter($0) }
    }

    func testSplitsACommentInTheMiddle() {
        assertScenario("// one| two", "// one\n// |two", configure: commentLanguage()) { self.enter($0) }
    }

    func testDocCommentMarkerIsKept() {
        assertScenario("/// doc|", "/// doc\n/// |", configure: commentLanguage()) { self.enter($0) }
    }

    func testCaretInsideTheMarkerDoesNotContinue() {
        assertScenario("/|/ one", "/\n|/ one", configure: commentLanguage()) { self.enter($0) }
    }

    func testCodeBeforeTheCommentDoesNotContinue() {
        assertScenario("x = 1; // one|", "x = 1; // one\n|", configure: commentLanguage()) { self.enter($0) }
    }

    func testOffByDefault() {
        assertScenario("// one|", "// one\n|", configure: { view in
            view.setState(TextViewState(text: view.text, theme: DefaultTheme(),
                                        language: TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)))
        }) { self.enter($0) }
    }

    // MARK: Markdown

    func testContinuesABullet() {
        assertScenario("- one|", "- one\n- |", configure: markdown) { self.enter($0) }
    }

    func testEachBulletCharacterIsKept() {
        assertScenario("* one|", "* one\n* |", configure: markdown) { self.enter($0) }
        assertScenario("+ one|", "+ one\n+ |", configure: markdown) { self.enter($0) }
    }

    func testNumbersCountUp() {
        assertScenario("1. one|", "1. one\n2. |", configure: markdown) { self.enter($0) }
        assertScenario("9) one|", "9) one\n10) |", configure: markdown) { self.enter($0) }
    }

    func testIndentedItemKeepsItsIndent() {
        assertScenario("  - one|", "  - one\n  - |", configure: markdown) { self.enter($0) }
    }

    func testCheckboxContinuesUnchecked() {
        assertScenario("- [x] done|", "- [x] done\n- [ ] |", configure: markdown) { self.enter($0) }
    }

    func testQuoteContinues() {
        assertScenario("> one|", "> one\n> |", configure: markdown) { self.enter($0) }
        assertScenario(">> one|", ">> one\n>> |", configure: markdown) { self.enter($0) }
    }

    func testEnterOnAnEmptyItemEndsTheList() {
        assertScenario("- one\n- |", "- one\n|", configure: markdown) { self.enter($0) }
        assertScenario("1. one\n2. |", "1. one\n|", configure: markdown) { self.enter($0) }
        assertScenario("> one\n> |", "> one\n|", configure: markdown) { self.enter($0) }
    }

    func testEnterInTheMiddleOfAnItemSplitsIt() {
        assertScenario("- one| two", "- one\n- |two", configure: markdown) { self.enter($0) }
    }

    func testCaretInsideTheMarkerOnlyBreaksTheLine() {
        assertScenario("-| one", "-\n|one", configure: markdown) { self.enter($0) }
    }

    func testPlainTextAndRulesAreUntouched() {
        assertScenario("hello|", "hello\n|", configure: markdown) { self.enter($0) }
        assertScenario("---|", "---\n|", configure: markdown) { self.enter($0) }
        assertScenario("**bold**|", "**bold**\n|", configure: markdown) { self.enter($0) }
    }

    func testEveryCaretContinuesItsOwnItem() {
        assertScenario("- a|\n- b|", "- a\n- |\n- b\n- |", configure: markdown) { self.enter($0) }
    }
}
