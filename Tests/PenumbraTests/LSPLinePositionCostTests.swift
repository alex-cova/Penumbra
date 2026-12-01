@testable import Penumbra
import XCTest

/// `lspLinePosition(at:)` runs on every edit, so it must not cost the document: the Unicode
/// line breaks are read when the line index is rebuilt, a bulk edit moves them instead of
/// scanning again, and a run of rows ended by U+2028 is crossed with a binary search.
final class LSPLinePositionCostTests: XCTestCase {
    /// Row and column counting only CR, LF and CRLF, by walking the string.
    private func referencePosition(at location: Int, in text: NSString) -> LinePosition {
        var row = 0
        var lineStart = 0
        var index = 0
        while index < location {
            let unit = text.character(at: index)
            if unit == 0x0D, index + 1 < text.length, text.character(at: index + 1) == 0x0A {
                if index + 1 >= location { break }
                index += 2
                row += 1
                lineStart = index
                continue
            }
            index += 1
            if unit == 0x0A || unit == 0x0D {
                row += 1
                lineStart = index
            }
        }
        return LinePosition(row: row, column: location - lineStart)
    }

    private func makeLineManager(_ text: String) -> (LineManager, StringView) {
        let stringView = StringView(string: text)
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        return (lineManager, stringView)
    }

    func testPositionsMatchAWalkOverMixedBreaks() {
        var generator = SystemRandomNumberGenerator()
        let pieces = ["a", "bc", "\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{2028}\u{2028}"]
        for _ in 0 ..< 20 {
            let text = (0 ..< 200).map { _ in pieces.randomElement(using: &generator)! }.joined()
            let (lineManager, _) = makeLineManager(text)
            let ns = text as NSString
            for location in 0 ... ns.length {
                let position = lineManager.lspLinePosition(at: location)
                XCTAssertEqual(position, referencePosition(at: location, in: ns), "\(location) in \(text.debugDescription)")
            }
        }
    }

    func testARebuildReadsTheBreaksSoAKeystrokeDoesNotScan() {
        let (lineManager, _) = makeLineManager("a\u{2028}b\nc")
        XCTAssertTrue(lineManager.areUnicodeLineBreaksPrepared)
    }

    func testALongRunOfUnicodeBreaksIsCrossedQuickly() {
        let rows = 100_000
        let text = String(repeating: "x\u{2028}", count: rows) + "end"
        let (lineManager, _) = makeLineManager(text)
        let end = (text as NSString).length
        XCTAssertEqual(lineManager.lspLinePosition(at: end), LinePosition(row: 0, column: end))
        // A walk back over every row took about rows × calls steps; the search takes log² rows.
        let start = Date()
        for _ in 0 ..< 2_000 {
            _ = lineManager.lspLinePosition(at: end)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
    }

    func testABulkEditKeepsTheBreaksWithoutRescanning() {
        let lines = (0 ..< TextEditHelper.bulkLineEditThreshold + 10).map { "line \($0)\u{2028}tail" }
        let original = lines.joined(separator: "\n")
        let (lineManager, stringView) = makeLineManager(original)
        let inserted = (0 ..< TextEditHelper.bulkLineEditThreshold + 10).map { "new\u{85}\($0)" }.joined(separator: "\n")
        let range = NSRange(location: 5, length: 40)
        _ = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
            .replaceText(in: range, with: inserted)
        XCTAssertTrue(lineManager.areUnicodeLineBreaksPrepared)
        let text = stringView.string as NSString
        let (fresh, _) = makeLineManager(text as String)
        for location in stride(from: 0, through: text.length, by: 97) {
            XCTAssertEqual(lineManager.lspLinePosition(at: location), fresh.lspLinePosition(at: location), "\(location)")
        }
    }
}
