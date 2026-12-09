@preconcurrency import AppKit
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

/// The matching-bracket highlight must not pair a code bracket with one inside a string or comment.
@MainActor
final class StructuralBracketHighlightTests: XCTestCase {
    private func highlighted(_ text: String, caret: Int) -> [Int] {
        let textView = makeFocusedTextView(text: "")
        let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        textView.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        textView.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
        textView.bracketPairEmphasis = .bordered(color: .red)
        textView.layoutIfNeeded()
        textView.selectedRange = NSRange(location: caret, length: 0)
        return textView.emphasisManager.getEmphases(for: EmphasisGroup.brackets).map(\.range.location).sorted()
    }

    func testAParenthesisInAStringIsNotThePartner() {
        XCTAssertEqual(highlighted("f(\")\", x)", caret: 2), [1, 8])
    }

    func testAParenthesisInACommentIsNotThePartner() {
        XCTAssertEqual(highlighted("f(a /* ) */, b)", caret: 2), [1, 14])
    }

    func testStringOpenerDoesNotPushTheMatchToALaterCodeCloser() {
        XCTAssertEqual(highlighted(#"f(g("("), x)"#, caret: 4), [3, 7])
    }

    func testPlainCodeStillMatches() {
        XCTAssertEqual(highlighted("f(a, (b))", caret: 2), [1, 8])
    }

    func testBackwardMatchSkipsAStringParenthesis() {
        XCTAssertEqual(highlighted("f(\"(\", x)", caret: 9), [1, 8])
    }

    func testABracketInsideAStringStillMatchesWithinTheString() {
        XCTAssertEqual(highlighted("\"(a)\"", caret: 2), [1, 3])
    }

    func testNestedBracketsBalanceForward() {
        XCTAssertEqual(highlighted("f((a), b)", caret: 2), [1, 8])
        XCTAssertEqual(highlighted("f((a), b)", caret: 3), [2, 4])
    }

    func testNestedBracketsBalanceBackward() {
        XCTAssertEqual(highlighted("f((a), b)", caret: 9), [1, 8])
        XCTAssertEqual(highlighted("f((a), b)", caret: 5), [2, 4])
    }

    func testAnUnmatchedBracketHighlightsNothing() {
        XCTAssertEqual(highlighted("f(a", caret: 2), [])
    }
}
