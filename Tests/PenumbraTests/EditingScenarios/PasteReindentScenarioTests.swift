import AppKit
import XCTest
@testable import Penumbra

final class PasteReindenterTests: XCTestCase {
    private func run(_ text: String, _ target: String) -> String {
        PasteReindenter.reindent(text, targetIndent: target, tabWidth: 4, lineBreak: "\n")
    }

    func testABlockCopiedWithItsIndentMovesToTheTarget() {
        XCTAssertEqual(run("        a {\n            b\n        }", "    "), "a {\n        b\n    }")
    }

    func testTextCopiedFromTheMiddleOfALineKeepsRelativeIndent() {
        XCTAssertEqual(run("foo {\n    bar\n}", "    "), "foo {\n        bar\n    }")
    }

    func testSingleLineIsUntouched() {
        XCTAssertEqual(run("    x", "        "), "    x")
    }

    func testBlankLinesStayEmpty() {
        XCTAssertEqual(run("  a\n\n  b", "    "), "a\n\n    b")
    }

    func testTabsCountAsTheTabWidth() {
        XCTAssertEqual(run("\ta\n\t\tb", "  "), "a\n  \tb")
    }

    func testCRLFSeparatorsAreKept() {
        XCTAssertEqual(run("  a\r\n  b", "    "), "a\r\n    b")
    }
}

@MainActor
final class PasteReindentScenarioTests: XCTestCase {
    private func on(_ view: TextView) { view.indentStrategy = .space(length: 4); view.reindentsPastedText = true }

    private func paste(_ text: String, _ view: TextView) {
        EditorPasteboard.general.string = text
        (view.window!.firstResponder as! TextInputView).paste(nil)
    }

    func testPastingAtAnIndentedLineStartReindents() {
        assertScenario("    |", "    a {\n        b\n    }|", configure: on) { self.paste("a {\n    b\n}", $0) }
    }

    func testOffByDefault() {
        assertScenario("    |", "    a {\n    b\n}|", configure: { $0.indentStrategy = .space(length: 4) }) { self.paste("a {\n    b\n}", $0) }
    }

    func testABlockPastedAtColumnZeroKeepsItsIndentation() {
        assertScenario("f {\n|\n}", "f {\n    a {\n        b\n    }|\n}", configure: on) {
            self.paste("    a {\n        b\n    }", $0)
        }
        assertScenario("f {\n|    foo\n}", "f {\n    a {\n    }\n|    foo\n}", configure: on) {
            self.paste("    a {\n    }\n", $0)
        }
    }

    func testABlockCopiedFromMidLineStillMovesToColumnZero() {
        assertScenario("|", "a {\n    b\n}|", configure: on) { self.paste("a {\n        b\n    }", $0) }
    }

    func testTextPushedDownByATrailingLineBreakKeepsItsIndentation() {
        assertScenario("f {\n    |foo\n}", "f {\n    a {\n    }\n    |foo\n}", configure: on) {
            self.paste("    a {\n    }\n", $0)
        }
    }

    func testATrailingLineBreakAddsNoSpacesToAnEmptyLine() {
        assertScenario("    |\nx", "    a\n    b\n|\nx", configure: on) { self.paste("a\nb\n", $0) }
    }

    func testPastingAfterTextIsNotReindented() {
        assertScenario("x |", "x a {\n    b\n}|", configure: on) { self.paste("a {\n    b\n}", $0) }
    }
}
