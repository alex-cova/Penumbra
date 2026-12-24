@testable import Umbra
import XCTest

final class IDERecentTitleTests: XCTestCase {
    private func titles(_ paths: String...) -> [String] {
        IDERecentTitle.titles(for: paths.map { URL(fileURLWithPath: $0) })
    }

    func testDifferentNamesStayShort() {
        XCTAssertEqual(titles("/work/app", "/work/lib"), ["app", "lib"])
    }

    func testTheSameNameShowsTheFolderItIsIn() {
        XCTAssertEqual(titles("/work/client/app", "/work/server/app", "/work/lib"), ["app — client", "app — server", "lib"])
    }

    func testTheFolderGrowsUntilItTellsThemApart() {
        XCTAssertEqual(titles("/a/src/app", "/b/src/app"), ["app — a/src", "app — b/src"])
    }

    func testAFolderInsideTheOther() {
        XCTAssertEqual(titles("/src/app", "/b/src/app"), ["app — /src", "app — b/src"])
    }

    func testAnEntryAtTheTopLevel() {
        XCTAssertEqual(titles("/app", "/work/app"), ["app — /", "app — work"])
    }
}
