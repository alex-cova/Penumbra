import Penumbra
import XCTest
@testable import Umbra

final class IDEKeybindingReportTests: XCTestCase {
    func testACleanFileHasNoLines() {
        XCTAssertTrue(IDEKeybindingFile.report(fileExists: true, fileProblem: nil, issues: []).isClean)
    }

    func testProblemsBecomeOneLineEachWithTheFileProblemFirst() {
        var map = Keymap.default_
        let issues = map.applyOverrides([("cmd+bogus", "toggleFindPanel"), ("cmd+j", "notACommand")])
        XCTAssertEqual(issues.count, 2)
        let report = IDEKeybindingFile.report(fileExists: true, fileProblem: "not an array", issues: issues)
        XCTAssertEqual(report.lines, ["not an array"] + issues.map { $0.message })
        XCTAssertFalse(report.isClean)
    }

    func testEntriesAreReportedByTheCheckThatSettingsUses() {
        var map = Keymap.default_
        IDEKeybindingFile.apply([("cmd+bogus", "toggleFindPanel"), ("cmd+j", "notACommand")], to: &map)
        let report = IDEKeybindingFile.report(fileExists: true, fileProblem: nil, issues: IDEKeybindingFile.lastIssues)
        XCTAssertEqual(report.lines.count, 2)
    }
}
