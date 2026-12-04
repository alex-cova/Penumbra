import XCTest
@testable import Umbra

/// CSV/TSV text becomes a table: quoting, line breaks, padding, delimiter detection and the row cap.
final class IDECSVTableTests: XCTestCase {
    func testPlainRecordsWithHeader() {
        let table = IDECSVTable.parse("a,b,c\n1,2,3\n4,5,6\n", delimiter: ",")
        XCTAssertEqual(table.header, ["a", "b", "c"])
        XCTAssertEqual(table.rows, [["1", "2", "3"], ["4", "5", "6"]])
        XCTAssertEqual(table.columnCount, 3)
        XCTAssertEqual(table.sourceLines, [1, 2])
        XCTAssertFalse(table.isTruncated)
    }

    func testQuotedFieldsHoldDelimitersQuotesAndLineBreaks() {
        let text = "name,note\n\"Smith, J\",\"said \"\"hi\"\"\"\n\"multi\nline\",x\nlast,y"
        let table = IDECSVTable.parse(text, delimiter: ",")
        XCTAssertEqual(table.rows[0], ["Smith, J", "said \"hi\""])
        XCTAssertEqual(table.rows[1], ["multi\nline", "x"])
        XCTAssertEqual(table.rows[2], ["last", "y"])
        // The record after a multi-line field starts on the buffer's line 4, not 3.
        XCTAssertEqual(table.sourceLines, [1, 2, 4])
    }

    func testCRLFAndLoneCarriageReturn() {
        let table = IDECSVTable.parse("a,b\r\n1,2\r3,4\r\n", delimiter: ",")
        XCTAssertEqual(table.rows, [["1", "2"], ["3", "4"]])
    }

    func testBlankLinesAndTrailingNewlineAddNoRows() {
        let table = IDECSVTable.parse("a,b\n\n1,2\n\n\n", delimiter: ",")
        XCTAssertEqual(table.rows, [["1", "2"]])
    }

    func testRaggedRowsArePaddedToTheWidest() {
        let table = IDECSVTable.parse("a\n1,2,3\n4\n", delimiter: ",")
        XCTAssertEqual(table.columnCount, 3)
        XCTAssertEqual(table.header, ["a", "", ""])
        XCTAssertEqual(table.rows, [["1", "2", "3"], ["4", "", ""]])
    }

    func testEmptyAndHeaderOnly() {
        XCTAssertEqual(IDECSVTable.parse("", delimiter: ","), .empty)
        let headerOnly = IDECSVTable.parse("a,b", delimiter: ",")
        XCTAssertEqual(headerOnly.header, ["a", "b"])
        XCTAssertTrue(headerOnly.rows.isEmpty)
    }

    func testEmptyQuotedFieldIsARecordNotABlankLine() {
        let table = IDECSVTable.parse("a\n\"\"\n", delimiter: ",")
        XCTAssertEqual(table.rows, [[""]])
    }

    func testNonASCIIText() {
        let table = IDECSVTable.parse("ciudad,país\nMálaga,España\n東京,日本", delimiter: ",")
        XCTAssertEqual(table.rows, [["Málaga", "España"], ["東京", "日本"]])
    }

    func testDelimiterDetection() {
        XCTAssertEqual(IDECSVTable.delimiter(forIdentifier: "csv", sample: "a,b,c\n"), ",")
        XCTAssertEqual(IDECSVTable.delimiter(forIdentifier: "csv", sample: "a;b;c\n1,5;2;3"), ";")
        XCTAssertEqual(IDECSVTable.delimiter(forIdentifier: "csv", sample: "\"a;b\",c\n"), ",")
        XCTAssertEqual(IDECSVTable.delimiter(forIdentifier: "csv", sample: "abc"), ",")
        XCTAssertEqual(IDECSVTable.delimiter(forIdentifier: "tsv", sample: "a,b\tc"), "\t")
    }

    func testTabSeparated() {
        let table = IDECSVTable.parse("a\tb\n1,5\t2\n", delimiter: "\t")
        XCTAssertEqual(table.rows, [["1,5", "2"]])
    }

    func testRowCapTruncates() {
        let rows = IDECSVTable.maximumRows + 10
        let text = "n\n" + (0..<rows).map(String.init).joined(separator: "\n")
        let table = IDECSVTable.parse(text, delimiter: ",")
        XCTAssertTrue(table.isTruncated)
        XCTAssertEqual(table.rows.count, IDECSVTable.maximumRows)
        XCTAssertEqual(table.rows.last, [String(IDECSVTable.maximumRows - 1)])
    }

    func testLanguageIdentifierKnowsCSVAndTSV() {
        XCTAssertEqual(IDELanguageSupport.displayName(forIdentifier: "csv"), "CSV")
        XCTAssertEqual(IDELanguageSupport.displayName(forIdentifier: "tsv"), "TSV")
    }

    func testColumnTitleFallsBackWhenHeaderBlank() {
        let table = IDECSVTable.parse("name,,city\nA,B,C\n", delimiter: ",")
        XCTAssertEqual(table.columnTitle(at: 0), "name")
        XCTAssertEqual(table.columnTitle(at: 1), "Column 2")
        XCTAssertEqual(table.columnTitle(at: 2), "city")
    }

    func testFormattedCopySingleColumnOmitsDelimiterQuoting() {
        let text = "name,note\n\"Smith, J\",\"said \"\"hi\"\"\"\n\"multi\nline\",ok\n"
        let table = IDECSVTable.parse(text, delimiter: ",")

        // Single column keeps commas and quotes unquoted, only quoting embedded line breaks.
        XCTAssertEqual(
            table.formattedCopy(rowOrder: [0, 1], columns: [0]),
            "Smith, J\n\"multi\nline\""
        )
        XCTAssertEqual(
            table.formattedCopy(rowOrder: [0, 1], columns: [1]),
            "said \"hi\"\nok"
        )
        XCTAssertEqual(
            table.formattedCopy(rowOrder: [0, 1], columns: [0], includeHeader: true),
            "name\nSmith, J\n\"multi\nline\""
        )
    }

    func testFormattedCopyMultipleColumnsUsesDelimiterQuoting() {
        let text = "name,city,score\n\"Smith, J\",Austin,10\nLee,Boston,20\n"
        let table = IDECSVTable.parse(text, delimiter: ",")

        XCTAssertEqual(
            table.formattedCopy(rowOrder: [1, 0], columns: [0, 2]),
            "Lee,20\n\"Smith, J\",10"
        )
        XCTAssertEqual(
            table.formattedCopy(rowOrder: [0, 1], columns: [0, 2], includeHeader: true),
            "name,score\n\"Smith, J\",10\nLee,20"
        )
        XCTAssertEqual(
            table.formattedCopy(rowOrder: [0], columns: nil),
            "\"Smith, J\",Austin,10"
        )
        XCTAssertEqual(
            table.formattedCopy(rowOrder: [0], columns: [99]),
            ""
        )
    }

    @MainActor
    func testTableViewColumnSelectionAndCopy() {
        let view = IDECSVTableView()
        let table = IDECSVTable.parse("id,email,role\n1,a@example.com,admin\n2,b@example.com,user\n3,c@example.com,guest\n", delimiter: ",")
        view.update(table)

        XCTAssertTrue(view.isCopyColumnButtonHidden)
        XCTAssertTrue(view.selectedColumnIndices.isEmpty)
        XCTAssertEqual(view.sortButtonTitle, "Sort")

        // Select one column and copy all its values.
        view.selectColumn(1)
        XCTAssertEqual(view.selectedColumnIndices, [1])
        XCTAssertFalse(view.isCopyColumnButtonHidden)
        XCTAssertTrue(view.footerText.contains("Column \"email\" selected"))
        XCTAssertTrue(view.footerText.contains("3 values"))
        XCTAssertEqual(
            view.copyTextForCurrentSelection(),
            "a@example.com\nb@example.com\nc@example.com"
        )
        XCTAssertEqual(
            view.copyText(forColumn: 1, includeHeader: true),
            "email\na@example.com\nb@example.com\nc@example.com"
        )

        // Extend to a second column.
        view.selectColumn(2, extending: true)
        XCTAssertEqual(view.selectedColumnIndices, [1, 2])
        XCTAssertTrue(view.footerText.contains("2 columns selected"))
        XCTAssertEqual(
            view.copyTextForCurrentSelection(),
            "a@example.com,admin\nb@example.com,user\nc@example.com,guest"
        )
    }

    @MainActor
    func testTableViewHeaderClickModifiers() {
        let view = IDECSVTableView()
        let table = IDECSVTable.parse("a,b,c,d\n1,2,3,4\n5,6,7,8\n", delimiter: ",")
        view.update(table)

        // Plain click selects one column.
        view.handleHeaderClick(column: 1)
        XCTAssertEqual(view.selectedColumnIndices, [1])

        // ⇧-click extends from anchor to clicked column.
        view.handleHeaderClick(column: 3, modifiers: .shift)
        XCTAssertEqual(view.selectedColumnIndices, [1, 2, 3])

        // ⌘-click toggles a column out of the selection.
        view.handleHeaderClick(column: 2, modifiers: .command)
        XCTAssertEqual(view.selectedColumnIndices, [1, 3])
        XCTAssertEqual(view.copyTextForCurrentSelection(), "2,4\n6,8")

        // Clicking the `#` row-number header clears column selection.
        view.handleHeaderClick(column: nil)
        XCTAssertTrue(view.selectedColumnIndices.isEmpty)
        XCTAssertTrue(view.isCopyColumnButtonHidden)
    }

    @MainActor
    func testTableViewSortingPreservesColumnSelectionAndCopyOrder() async {
        let view = IDECSVTableView()
        let table = IDECSVTable.parse("name,score\nCharlie,30\nAlice,100\nBob,20\n", delimiter: ",")
        view.update(table)
        view.selectColumn(0)

        view.sort(byColumn: 1, ascending: true)
        XCTAssertEqual(view.sortButtonTitle, "Sort: score")

        // Wait for the detached sort to publish.
        for _ in 0..<50 where view.displayRowOrder != [2, 0, 1] {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(view.displayRowOrder, [2, 0, 1])
        XCTAssertEqual(view.selectedColumnIndices, [0])
        XCTAssertEqual(view.copyTextForCurrentSelection(), "Bob\nCharlie\nAlice")

        // Clearing sort returns to original order synchronously.
        view.sort(byColumn: nil)
        XCTAssertEqual(view.sortButtonTitle, "Sort")
        XCTAssertEqual(view.displayRowOrder, [0, 1, 2])
        XCTAssertEqual(view.copyTextForCurrentSelection(), "Charlie\nAlice\nBob")
    }
}
