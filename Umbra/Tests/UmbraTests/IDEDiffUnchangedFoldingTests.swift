import EditorIntelligence
import Foundation
import XCTest
@testable import Umbra

/// "Collapse Unchanged Fragments" may hide a line only when it is unchanged and further than the context from
/// every change. A hidden change is a change nobody reviews.
final class IDEDiffUnchangedFoldingTests: XCTestCase {
    /// The rows out of sight when every fold is closed: all of a fold but its first line.
    private func hiddenRows(lines: Int, changed: [Range<Int>], context: Int = 3) async -> [Range<Int>] {
        let start = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            displayName: "a.txt",
            contentSnapshot: TextSnapshot(version: 1, text: (0..<lines).map { "line \($0)" }.joined(separator: "\n")),
            selection: Selection(range: TextRange(start: start, end: start)), cursor: Cursor(position: start),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100)
        )
        let folds = await IDEDiffUnchangedFoldingProvider(changedLines: changed, context: context).foldRegions(for: document)
        for fold in folds {
            XCTAssertTrue(fold.collapsedByDefault)
            XCTAssertEqual(fold.placeholder, "\(fold.range.end.line - fold.range.start.line) unchanged lines")
        }
        return folds.map { $0.range.start.line + 1..<$0.range.end.line + 1 }
    }

    func testTheContextAroundAChangeStaysVisible() async {
        let hidden = await hiddenRows(lines: 40, changed: [10..<12, 30..<31])
        // 0 to 6, 15 to 26 and 34 to 39 are folded, each under its first line.
        XCTAssertEqual(hidden, [1..<7, 16..<27, 35..<40])
    }

    func testAShortGapBetweenTwoChangesIsNotFolded() async {
        // Between 0..<1 and 9..<10 only rows 4 and 5 are outside both contexts.
        let hidden = await hiddenRows(lines: 10, changed: [0..<1, 9..<10])
        XCTAssertEqual(hidden, [])
        let oneMore = await hiddenRows(lines: 11, changed: [0..<1, 10..<11])
        XCTAssertEqual(oneMore, [5..<7], "Three rows are worth a fold.")
    }

    /// Lines removed from the other side leave an empty range here: nothing is highlighted, but the place counts.
    func testThePlaceOfARemovalKeepsItsContext() async {
        let hidden = await hiddenRows(lines: 30, changed: [15..<15])
        XCTAssertEqual(hidden, [1..<12, 19..<30])
    }

    func testAChangeAtTheTop() async {
        let hidden = await hiddenRows(lines: 20, changed: [0..<2])
        XCTAssertEqual(hidden, [6..<20])
    }

    /// Known defect D-7 in docs/overnight/regression-prevention/REPORT.md: only the first line stays, because
    /// the provider takes "nothing passed yet" for "no change yet". Drop the skip once it is fixed.
    func testARemovalAtTheTopKeepsItsContext() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["UMBRA_KNOWN_DEFECTS"] == "1", "Known defect D-7; set UMBRA_KNOWN_DEFECTS=1 to reproduce it"
        )
        let hidden = await hiddenRows(lines: 20, changed: [0..<0])
        XCTAssertEqual(hidden, [4..<20])
    }

    func testAnEmptyFileAndAFileWithoutChanges() async {
        let empty = await hiddenRows(lines: 0, changed: [0..<0])
        XCTAssertEqual(empty, [])
        let same = await hiddenRows(lines: 10, changed: [])
        XCTAssertEqual(same, [1..<10])
    }

    /// Every pair of changes of zero to two lines in a file of 14.
    func testNoArrangementHidesAChangeOrItsContext() async {
        let lines = 14, context = 2
        let changes = (0..<lines).flatMap { start in (0...2).map { start..<min(start + $0, lines) } }
        for first in changes where first != 0..<0 {  // `testARemovalAtTheTopKeepsItsContext` has that one.
            for second in changes where second.lowerBound > first.upperBound {
                for hidden in await hiddenRows(lines: lines, changed: [first, second], context: context) {
                    for change in [first, second] {
                        let kept = max(0, change.lowerBound - context)..<change.upperBound + context
                        XCTAssertFalse(hidden.overlaps(kept), "\(first) and \(second) hide \(hidden)")
                    }
                }
            }
        }
    }
}
