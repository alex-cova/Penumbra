import XCTest
@_spi(Testing) import Penumbra
@testable import PenumbraLanguages

final class QueryOverrideTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("queries-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("rust"), withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        BundledLanguages.setQueryOverrides(directory: nil)
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ text: String, as name: String) throws {
        try Data(text.utf8).write(to: directory.appendingPathComponent("rust/\(name)"))
    }

    private final class Problems: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var all: [String] { lock.withLock { stored } }
        func add(_ problem: String) { lock.withLock { stored.append(problem) } }
    }

    private func rust(_ problems: Problems) throws -> TreeSitterLanguage {
        BundledLanguages.setQueryOverrides(directory: directory) { problems.add($0) }
        return try XCTUnwrap(BundledLanguages.language(forIdentifier: "rust"))
    }

    func testAnOverrideReplacesTheBundledHighlights() throws {
        try write("(line_comment) @keyword", as: "highlights.scm")
        let problems = Problems()
        let language = try rust(problems)
        XCTAssertEqual(language.highlightsQueryTextForTesting, "(line_comment) @keyword")
        XCTAssertEqual(language.lineCommentPrefix, "//")
        XCTAssertEqual(problems.all, [])
    }

    func testAnInvalidOverrideKeepsTheBundledQueryAndReports() throws {
        try write("(not_a_node) @keyword", as: "highlights.scm")
        let problems = Problems()
        let language = try rust(problems)
        XCTAssertNotEqual(language.highlightsQueryTextForTesting, "(not_a_node) @keyword")
        XCTAssertNotNil(language.highlightsQueryTextForTesting)
        XCTAssertEqual(problems.all.count, 1)
        XCTAssertTrue(problems.all[0].hasPrefix("rust/highlights.scm"), problems.all[0])
    }

    func testRemovingTheDirectoryRestoresTheBundledQuery() throws {
        try write("(line_comment) @keyword", as: "highlights.scm")
        _ = try rust(Problems())
        BundledLanguages.setQueryOverrides(directory: nil)
        let language = try XCTUnwrap(BundledLanguages.language(forIdentifier: "rust"))
        XCTAssertNotEqual(language.highlightsQueryTextForTesting, "(line_comment) @keyword")
    }
}
