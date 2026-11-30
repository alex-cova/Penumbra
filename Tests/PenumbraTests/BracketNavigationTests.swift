import XCTest
import AppKit
import TestTreeSitterLanguages
@testable import Penumbra

final class BracketNavigationTests: XCTestCase {
    private func target(_ text: String, caret: Int) -> Int? {
        BracketNavigation.target(from: caret, in: text as NSString, windowStart: 0)
    }

    func testCaretAfterClosingBracketLandsAfterOpeningBracket() {
        XCTAssertEqual(target("foo(bar)", caret: 8), 4)
    }

    func testCaretAfterOpeningBracketLandsAfterClosingBracket() {
        XCTAssertEqual(target("foo(bar)", caret: 4), 8)
    }

    func testCaretBeforeOpeningBracketLandsBeforeClosingBracket() {
        XCTAssertEqual(target("foo(bar)", caret: 3), 7)
    }

    func testCaretBeforeClosingBracketLandsBeforeOpeningBracket() {
        XCTAssertEqual(target("foo(bar)", caret: 7), 3)
    }

    func testPressingTwiceReturnsToTheStart() {
        let first = target("foo(bar)", caret: 8)
        XCTAssertEqual(first.flatMap { target("foo(bar)", caret: $0) }, 8)
    }

    func testNestedBracketsMatchTheirOwnPartner() {
        // a ( b ( c ) d )
        // 0 1 2 3 4 5 6 7
        XCTAssertEqual(target("a(b(c)d)", caret: 6), 4, "after the inner ) → after the inner (")
        XCTAssertEqual(target("a(b(c)d)", caret: 8), 2, "after the outer ) → after the outer (")
    }

    func testDifferentBracketKindsDoNotCountAsNesting() {
        // { [ ( x ) ] }
        let text = "{[(x)]}"
        XCTAssertEqual(target(text, caret: 7), 1, "after } → after {")
        XCTAssertEqual(target(text, caret: 6), 2, "after ] → after [")
    }

    func testCaretInsideABlockMovesAfterTheEnclosingOpeningBracket() {
        XCTAssertEqual(target("x(ab cd)", caret: 4), 2)
    }

    func testEnclosingSearchSkipsBalancedPairs() {
        // caret after "(b)" inside the braces: the enclosing bracket is {, not (.
        XCTAssertEqual(target("{a (b) c}", caret: 7), 1)
    }

    func testNoBracketsMeansNoTarget() {
        XCTAssertNil(target("abc", caret: 2))
    }

    func testUnbalancedOpeningBracketStaysPut() {
        // Nothing balances the "(", so the enclosing search lands right after it, where the caret is.
        XCTAssertEqual(target("foo(", caret: 4), 4)
    }

    func testQuotesAreNotBrackets() {
        XCTAssertNil(target("\"abc\"", caret: 5))
    }

    func testMatchingBeyondTheSearchWindowIsNotFound() {
        let text = "(" + String(repeating: "x", count: BracketNavigation.searchLimit + 100) + ")"
        let length = (text as NSString).length
        let found = BracketNavigation.target(from: length, documentLength: length) { range in
            (text as NSString).substring(with: range)
        }
        XCTAssertNil(found, "The partner is farther than the bounded window")
    }

    func testWindowOffsetIsAppliedToTheResult() {
        let text = "foo(bar)"
        let found = BracketNavigation.target(from: 8, documentLength: 8) { range in
            (text as NSString).substring(with: range)
        }
        XCTAssertEqual(found, 4)
        // The same text embedded far into a larger document: locations stay absolute.
        let padded = String(repeating: " ", count: 10_000) + text
        let length = (padded as NSString).length
        let paddedFound = BracketNavigation.target(from: length, documentLength: length) { range in
            (padded as NSString).substring(with: range)
        }
        XCTAssertEqual(paddedFound, 10_004)
    }
}

/// Brackets inside strings and comments are not partners (audit:
/// `docs/audit/core-editor/evidence/bracket-navigation-fixture.swift`, where the caret landed after
/// the `}` in `print("}")`). Through the production action with a syntax tree, and through the line
/// scan used without one.
@MainActor
final class BracketNavigationLiteralTests: XCTestCase {
    private func makeTextView(_ text: String) -> TextView {
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        view.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        return view
    }

    private func lexicalTarget(_ text: String, caret: Int) -> Int? {
        let ns = text as NSString
        return BracketNavigation.target(from: caret, in: ns, windowStart: 0, isStructural: { location in
            let lineStart = ns.lineRange(for: NSRange(location: location, length: 0)).location
            return TextInputView.lexicalDelimiterContext(
                lineBefore: ns.substring(with: NSRange(location: lineStart, length: location - lineStart))
            ) == .code
        })
    }

    private func jump(_ text: String, caretAfter marker: String, backwards: Bool = false) -> Int {
        let view = makeTextView(text)
        let ns = text as NSString
        let location = ns.range(of: marker, options: backwards ? .backwards : []).location + (marker as NSString).length
        view.selectedRange = NSRange(location: location, length: 0)
        XCTAssertTrue(view.perform(EditorActionID("goToMatchingBracket")))
        return view.selectedRange.location
    }

    func testTheAuditFixtureLandsAfterTheStructuralBrace() {
        let text = "func f() { print(\"}\") }"
        XCTAssertEqual(jump(text, caretAfter: "{"), (text as NSString).length)
        XCTAssertEqual(lexicalTarget(text, caret: 10), (text as NSString).length)
    }

    func testFromTheClosingBraceBackOverAStringOpener() {
        let text = "x = { a: \"{\", b: '{' }"
        let length = (text as NSString).length
        let view = makeTextView(text)
        view.selectedRange = NSRange(location: length, length: 0)
        _ = view.perform(EditorActionID("goToMatchingBracket"))
        XCTAssertEqual(view.selectedRange.location, 5)
        XCTAssertEqual(lexicalTarget(text, caret: length), 5)
    }

    func testBracketsInCommentsAreSkipped() {
        let text = "if (a) { // }\n  b() /* } */\n}"
        XCTAssertEqual(jump(text, caretAfter: "{"), (text as NSString).length)
    }

    func testTheEnclosingBracketIgnoresOnesInStrings() {
        let text = "call(\"(\", x"
        // Caret after `x`: the innermost enclosing opener is the call's `(`, not the one in the string.
        XCTAssertEqual(lexicalTarget(text, caret: (text as NSString).length), 5)
    }

    func testABracketInsideAStringDoesNotStartAJump() {
        let text = "s = \"(\"; t = 1"
        XCTAssertNil(lexicalTarget(text, caret: 6))
    }

    func testNestedAndUnbalancedCodeStillWorks() {
        XCTAssertEqual(lexicalTarget("a(b(c)d)", caret: 2), 8)
        // No partner: the fallback is "after the enclosing opener", where the caret already is.
        XCTAssertEqual(lexicalTarget("a(b", caret: 2), 2)
    }
}
