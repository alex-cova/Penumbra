import XCTest

@testable import Umbra

final class IDEAgentTableColumnsTests: XCTestCase {
    func testColumnsThatFitTakeTheirNaturalWidth() {
        let result = IDEAgentTableColumns.widths(natural: [60, 120, 40], floors: [60, 96, 40], available: 400)
        XCTAssertEqual(result.widths, [60, 120, 40])
        XCTAssertFalse(result.overflows)
    }

    func testAWideColumnGivesUpWidthDownToItsFloorAndTheTableFits() {
        // Natural 60 + 400 + 40 = 500 does not fit in 300; the floors (60, 96, 40) leave 104 to share.
        let result = IDEAgentTableColumns.widths(natural: [60, 400, 40], floors: [60, 96, 40], available: 300)
        XCTAssertEqual(result.widths[0], 60, "a column at its floor has nothing to give")
        XCTAssertEqual(result.widths[2], 40)
        XCTAssertEqual(result.widths[1], 200, accuracy: 0.001)
        XCTAssertEqual(result.total, 300, accuracy: 0.001)
        XCTAssertFalse(result.overflows)
    }

    func testTheSpaceIsSharedInProportionToWhatEachColumnCanGive() {
        let result = IDEAgentTableColumns.widths(natural: [196, 396], floors: [96, 96], available: 392)
        // Floors take 192; the 200 left is split 100 : 300 between wants of 100 and 300.
        XCTAssertEqual(result.widths[0], 96 + 50, accuracy: 0.001)
        XCTAssertEqual(result.widths[1], 96 + 150, accuracy: 0.001)
    }

    func testFloorsThatDoNotFitScrollTheTable() {
        let result = IDEAgentTableColumns.widths(natural: [200, 300, 300], floors: [96, 96, 96], available: 250)
        XCTAssertEqual(result.widths, [96, 96, 96])
        XCTAssertTrue(result.overflows)
    }

    func testFloorsThatExactlyFillTheWidthDoNotScroll() {
        let result = IDEAgentTableColumns.widths(natural: [200, 300], floors: [96, 96], available: 192)
        XCTAssertFalse(result.overflows)
    }

    func testAFloorNeverExceedsTheNaturalWidth() {
        let result = IDEAgentTableColumns.widths(natural: [30, 300], floors: [96, 96], available: 200)
        XCTAssertEqual(result.widths[0], 30, "a narrow column is not widened to the text floor")
    }

    func testNumericColumnsKeepTheirWholeWidth() {
        XCTAssertEqual(IDEAgentTableColumns.floor(natural: 150, isNumeric: true), 150)
        XCTAssertEqual(IDEAgentTableColumns.floor(natural: 150, isNumeric: false), IDEAgentTableColumns.textFloor)
        let result = IDEAgentTableColumns.widths(natural: [50, 500], floors: [
            IDEAgentTableColumns.floor(natural: 50, isNumeric: true),
            IDEAgentTableColumns.floor(natural: 500, isNumeric: false)], available: 200)
        XCTAssertEqual(result.widths[0], 50, "the figure column does not shrink")
    }

    func testWhatCountsAsANumericColumn() {
        XCTAssertTrue(IDEAgentTableColumns.isNumeric(["1", "2.5", "", "-3"]))
        XCTAssertTrue(IDEAgentTableColumns.isNumeric(["$1,200", "45%", "+7"]))
        XCTAssertFalse(IDEAgentTableColumns.isNumeric(["1", "two"]))
        XCTAssertFalse(IDEAgentTableColumns.isNumeric(["", " "]), "a column with nothing in it is not numeric")
        XCTAssertFalse(IDEAgentTableColumns.isNumeric(["v1.2.3"]))
    }
}
