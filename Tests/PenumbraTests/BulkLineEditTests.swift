import XCTest
@testable import Penumbra

final class BulkLineEditTests: XCTestCase {
    func testReplacingThousandsOfLinesRebuildsTheIndex() {
        let text = (0 ..< 3_000).map { "line \($0)" }.joined(separator: "\n")
        let stringView = StringView(string: text)
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let helper = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
        let result = helper.replaceText(in: NSRange(location: 0, length: (text as NSString).length), with: "x")
        XCTAssertTrue(result.lineChangeSet.structureRebuilt)
        XCTAssertEqual(lineManager.lineCount, 1)
        XCTAssertEqual(stringView.substring(in: NSRange(location: 0, length: stringView.length)), "x")
        let undone = helper.replaceText(in: NSRange(location: 0, length: 1), with: text)
        XCTAssertTrue(undone.lineChangeSet.structureRebuilt)
        XCTAssertEqual(lineManager.lineCount, 3_000)
        XCTAssertEqual(lineManager.line(atRow: 2_999).data.length, ("line 2999" as NSString).length)
    }

    func testAShortEditStaysIncremental() {
        let stringView = StringView(string: "one\ntwo")
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let helper = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
        let result = helper.replaceText(in: NSRange(location: 0, length: 0), with: "x")
        XCTAssertFalse(result.lineChangeSet.structureRebuilt)
        XCTAssertEqual(lineManager.lineCount, 2)
    }
}
