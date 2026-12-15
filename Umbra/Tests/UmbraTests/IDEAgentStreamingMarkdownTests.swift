import XCTest

@testable import Umbra

final class IDEAgentStreamingMarkdownTests: XCTestCase {
    private func tables(_ blocks: [IDEAgentMarkdownBlock]) -> [IDEAgentMarkdownTable] {
        blocks.compactMap { if case .table(let table) = $0 { table } else { nil } }
    }

    func testAHeaderWaitsForItsDelimiterRow() {
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("Intro\n\n| Caller | Currency |\n"), [.paragraph("Intro")])
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("Intro\n\n| Caller | Currency |\n|---"), [.paragraph("Intro")])
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("Intro\n\n| Caller | Currency |\n|---|---|\n").count, 1 + 1)
    }

    func testARowAppearsWhenItsLineEnds() {
        let head = "| A | B |\n|---|---|\n"
        XCTAssertEqual(tables(IDEAgentStreamingMarkdown.parse(head + "| 1 | 2 |\n| 3")).first?.rows, [["1", "2"]])
        XCTAssertEqual(tables(IDEAgentStreamingMarkdown.parse(head + "| 1 | 2 |\n| 3 | 4")).first?.rows, [["1", "2"]])
        XCTAssertEqual(tables(IDEAgentStreamingMarkdown.parse(head + "| 1 | 2 |\n| 3 | 4 |\n")).first?.rows, [["1", "2"], ["3", "4"]])
    }

    func testAnUnfinishedRowIsNeverShownWithTheWrongCells() {
        let text = "| A | B |\n|---|---|\n| 1 | 2 |\n| 3"
        for cut in text.indices {
            for table in tables(IDEAgentStreamingMarkdown.parse(String(text[..<cut]))) {
                XCTAssertTrue(table.rows.allSatisfy { $0 == ["1", "2"] }, "at \(text[..<cut].debugDescription): \(table.rows)")
            }
        }
    }

    func testProseWithoutPipesIsDrawnAsItArrives() {
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("The drift comes from"), [.paragraph("The drift comes from")])
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("one\ntwo thr"), [.paragraph("one\ntwo thr")])
    }

    func testAPipeInProseIsHeldOnlyUntilItsLineEnds() {
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("Use a | b"), [])
        XCTAssertEqual(IDEAgentStreamingMarkdown.parse("Use a | b\n\nnext"), [.paragraph("Use a | b"), .paragraph("next")])
    }

    func testAFinishedMessageShowsEverything() {
        let text = "Use a | b"
        XCTAssertEqual(IDEAgentMarkdown.parse(text), [.paragraph("Use a | b")])
    }

    func testTheStreamedPrefixOfAMessageNeverLosesWhatWasAlreadyDrawnAboveTheTable() {
        let text = "Before.\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\nAfter."
        var sawTable = false
        for cut in text.indices {
            let blocks = IDEAgentStreamingMarkdown.parse(String(text[..<cut]))
            if cut >= text.index(text.startIndex, offsetBy: 8) {
                XCTAssertEqual(blocks.first, .paragraph("Before."), "at \(text[..<cut].debugDescription)")
            }
            if !tables(blocks).isEmpty { sawTable = true }
        }
        XCTAssertTrue(sawTable)
    }
}
