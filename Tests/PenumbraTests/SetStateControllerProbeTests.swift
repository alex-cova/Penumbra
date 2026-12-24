@preconcurrency import AppKit
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

/// Every document Umbra opens arrives through `setState`, which swaps the `StringView`. Each controller that reads the
/// text on its own must follow the swap (D17: the bracket highlight did not). One feature per controller, on a view
/// that was first created with different text.
@MainActor
final class SetStateControllerProbeTests: XCTestCase {
    private func makeView(_ text: String) -> TextView {
        let textView = makeFocusedTextView(text: "old text that is gone\nsecond old line")
        let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        textView.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        textView.layoutIfNeeded()
        return textView
    }

    func testOccurrenceHighlightReadsTheNewText() async throws {
        let textView = makeView("foo bar foo baz foo")
        textView.highlightsOccurrencesOfSelection = true
        textView.selectedRange = NSRange(location: 0, length: 3)
        await waitForCondition("the occurrences") { !textView.emphasisManager.getEmphases(for: EmphasisGroup.occurrences).isEmpty }
        XCTAssertEqual(textView.emphasisManager.getEmphases(for: EmphasisGroup.occurrences).count, 3)
    }

    func testWordSelectionReadsTheNewText() {
        let textView = makeView("alpha beta gamma")
        textView.selectedRange = NSRange(location: 7, length: 0)
        textView.selectNextOccurrence()
        XCTAssertEqual(textView.selectedRange, NSRange(location: 6, length: 4))
    }

    func testVerticalMovementReadsTheNewText() {
        let textView = makeView("first line\nsecond line\nthird")
        textView.selectedRange = NSRange(location: 3, length: 0)
        send(keyEvent(keyCode: TestKeyCode.downArrow, characters: ""), to: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 14, length: 0))
    }

    func testEnterIndentReadsTheNewText() {
        let textView = makeView("    indented")
        textView.selectedRange = NSRange(location: 12, length: 0)
        textView.insertText("\n")
        XCTAssertEqual(textView.text, "    indented\n    ")
    }

    func testCommentToggleReadsTheNewText() {
        let textView = makeView("let x = 1")
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.toggleComment()
        XCTAssertEqual(textView.text, "// let x = 1")
    }

    func testBracketHighlightReadsTheNewText() {
        let textView = makeView("f(a)")
        textView.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
        textView.bracketPairEmphasis = .bordered(color: .red)
        textView.selectedRange = NSRange(location: 2, length: 0)
        XCTAssertEqual(textView.emphasisManager.getEmphases(for: EmphasisGroup.brackets).count, 2)
    }

    func testFindReadsTheNewText() {
        let textView = makeView("one two one")
        let results = textView.search(for: SearchQuery(text: "one"))
        XCTAssertEqual(results.count, 2)
    }
}
