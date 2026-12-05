import XCTest
@testable import Penumbra

final class IndentGuideGeometryTests: XCTestCase {
    func testIndentColumnsCountTabsAsTheTabWidth() {
        XCTAssertEqual(IndentGuideGeometry.indentColumns(of: "    x", tabWidth: 4, isWholeLine: true), 4)
        XCTAssertEqual(IndentGuideGeometry.indentColumns(of: "\t  x", tabWidth: 4, isWholeLine: true), 6)
        XCTAssertEqual(IndentGuideGeometry.indentColumns(of: "x", tabWidth: 4, isWholeLine: true), 0)
    }

    func testABlankLineHasNoIndent() {
        XCTAssertNil(IndentGuideGeometry.indentColumns(of: "    ", tabWidth: 4, isWholeLine: true))
        XCTAssertNil(IndentGuideGeometry.indentColumns(of: "", tabWidth: 4, isWholeLine: true))
        // A truncated probe that is all whitespace is not known to be blank.
        XCTAssertEqual(IndentGuideGeometry.indentColumns(of: "        ", tabWidth: 4, isWholeLine: false), 8)
    }

    func testBlankLinesTakeTheSmallerNeighbouringLevel() {
        // body (level 1), blank, body (level 1): the guide runs through the blank
        XCTAssertEqual(IndentGuideGeometry.levels(indents: [4, nil, 4], tabWidth: 4), [1, 1, 1])
        // end of a deeper block, blank, dedented line: the blank takes the smaller
        XCTAssertEqual(IndentGuideGeometry.levels(indents: [8, nil, 4], tabWidth: 4), [2, 1, 1])
        XCTAssertEqual(IndentGuideGeometry.levels(indents: [nil, nil], tabWidth: 4), [0, 0])
        XCTAssertEqual(IndentGuideGeometry.levels(indents: [nil, 4], tabWidth: 4), [1, 1])
    }

    private func rows(_ levels: [Int]) -> [IndentGuideGeometry.Row] {
        levels.enumerated().map { .init(y: CGFloat($0.offset) * 10, height: 10, level: $0.element) }
    }

    func testAGuideSpansEveryConsecutiveRowThatReachesItsLevel() {
        let frames = IndentGuideGeometry.frames(rows: rows([0, 1, 2, 2, 1, 0]), originX: 100, levelWidth: 20,
                                                thickness: 1, clip: CGRect(x: 0, y: 0, width: 500, height: 100))
        XCTAssertEqual(frames.sorted { $0.minX < $1.minX }, [
            CGRect(x: 100, y: 10, width: 1, height: 40), // level 1: rows 1-4
            CGRect(x: 120, y: 20, width: 1, height: 20), // level 2: rows 2-3
        ])
    }

    func testARunBrokenByAShallowRowBecomesTwoSegments() {
        let frames = IndentGuideGeometry.frames(rows: rows([1, 0, 1]), originX: 0, levelWidth: 20, thickness: 1,
                                                clip: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(frames.count, 2)
    }

    func testFramesAreClippedToTheViewport() {
        let frames = IndentGuideGeometry.frames(rows: rows([1, 1, 1, 1]), originX: 0, levelWidth: 20, thickness: 1,
                                                clip: CGRect(x: 0, y: 10, width: 100, height: 20))
        XCTAssertEqual(frames, [CGRect(x: 0, y: 10, width: 1, height: 20)])
    }

    func testAGapBetweenRowsStartsANewSegment() {
        // a folded region: rows 0-1, then a jump
        let split = [IndentGuideGeometry.Row(y: 0, height: 10, level: 1), .init(y: 50, height: 10, level: 1)]
        XCTAssertEqual(IndentGuideGeometry.frames(rows: split, originX: 0, levelWidth: 20, thickness: 1,
                                                  clip: CGRect(x: 0, y: 0, width: 100, height: 100)).count, 2)
    }

    func testNoIndentNoGuides() {
        XCTAssertEqual(IndentGuideGeometry.frames(rows: rows([0, 0]), originX: 0, levelWidth: 20, thickness: 1,
                                                  clip: CGRect(x: 0, y: 0, width: 100, height: 100)), [])
    }
}
