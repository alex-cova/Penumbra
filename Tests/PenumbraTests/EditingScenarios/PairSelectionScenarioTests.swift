import AppKit
import XCTest
@testable import Penumbra

@MainActor
final class PairSelectionScenarioTests: XCTestCase {
    private func inside(_ view: TextView) { view.selectInsidePair() }

    func testSelectsTheContentsOfTheBrackets() {
        assertScenario("f(a, |b)", "f(«a, b»)") { $0.selectInsidePair() }
    }

    func testAgainSelectsTheBracketsToo() {
        assertScenario("f(«a, b»)", "f«(a, b)»") { $0.selectInsidePair() }
    }

    func testAgainGoesOneLevelOut() {
        assertScenario("g(f«(a, b)»)", "g(«f(a, b)»)") { $0.selectInsidePair() }
    }

    func testQuotesAreSelectedByTheirContents() {
        assertScenario("x = \"he|llo\"", "x = \"«hello»\"") { $0.selectInsidePair() }
        assertScenario("x = \"«hello»\"", "x = «\"hello\"»") { $0.selectInsidePair() }
    }

    func testTheInnermostPairWins() {
        assertScenario("{ f(\"a|b\") }", "{ f(\"«ab»\") }") { $0.selectInsidePair() }
    }

    func testEmptyBracketsSelectTheBracketsThemselves() {
        assertScenario("f(|)", "f«()»") { $0.selectInsidePair() }
    }

    func testNothingAroundLeavesTheCaret() {
        assertScenario("a| b", "a| b") { $0.selectInsidePair() }
    }

    func testEveryCaretSelectsItsOwnPair() {
        assertScenario("(a|) [b|]", "(«a») [«b»]") { $0.selectInsidePair() }
    }

    func testABracketInsideAStringIsNotAPair() {
        assertScenario("\"a)|b\"", "\"«a)b»\"") { $0.selectInsidePair() }
    }

    func testUnwrapRemovesTheDelimitersAndKeepsTheContents() {
        assertScenario("f(a, |b)", "fa, |b") { $0.unwrapSelection() }
        assertScenario("x = \"he|llo\"", "x = he|llo") { $0.unwrapSelection() }
    }

    func testUnwrapOfASelectedPairSelectsTheContents() {
        assertScenario("f«(a)»", "f«a»") { $0.unwrapSelection() }
    }

    func testUnwrapTakesTheInnermostPair() {
        assertScenario("[(a|)]", "[a|]") { $0.unwrapSelection() }
    }

    func testUnwrapWithNothingAroundDoesNothing() {
        assertScenario("a| b", "a| b") { $0.unwrapSelection() }
    }
}
