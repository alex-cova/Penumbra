import XCTest
@testable import Umbra

/// Go to File and symlinked folders: what a link leads to is findable under the link's own path, and a
/// link can't make the index loop, repeat the project, or walk a tree that holds the project.
@MainActor
final class IDEPaletteSymlinkTests: XCTestCase, @unchecked Sendable {
    private var base: URL!
    private var root: URL!
    private var outside: URL!

    override func setUp() async throws {
        try await MainActor.run {
            let created = FileManager.default.temporaryDirectory.appendingPathComponent("palette-link-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
            base = URL(fileURLWithPath: String(cString: realpath(created.path, nil)))
            root = base.appendingPathComponent("project")
            outside = base.appendingPathComponent("outside")
            try makeFile(root.appendingPathComponent("real/inside.txt"))
            try makeFile(outside.appendingPathComponent("nested/deep.txt"))
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func makeFile(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    private func link(_ link: URL, to destination: URL) throws {
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
    }

    private func path(_ relative: String) -> String { root.appendingPathComponent(relative).path }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func builtIndexer() async throws -> IDEPaletteFileIndexer {
        let indexer = IDEPaletteFileIndexer()
        indexer.setRoot(root)
        try await wait { indexer.index.entry(forPath: self.path("real/inside.txt")) != nil }
        return indexer
    }

    private func relativePaths(_ indexer: IDEPaletteFileIndexer, _ candidates: [String]) -> [String] {
        candidates.filter { indexer.index.entry(forPath: path($0)) != nil }
    }

    func testFilesBehindALinkAreFoundUnderTheLinksPath() async throws {
        try link(root.appendingPathComponent("linked"), to: outside)
        let indexer = try await builtIndexer()

        let entry = try XCTUnwrap(indexer.index.entry(forPath: path("linked/nested/deep.txt")))
        XCTAssertEqual(entry.relativePath, "linked/nested/deep.txt")
        XCTAssertEqual(entry.url.path, path("linked/nested/deep.txt"))
        XCTAssertNil(indexer.index.entry(forPath: path("linked")), "a linked folder is not a file")
    }

    func testLinksIntoTheProjectOrAboveItAreNotWalked() async throws {
        try link(root.appendingPathComponent("again"), to: root.appendingPathComponent("real"))
        try link(root.appendingPathComponent("self"), to: root)
        try link(root.appendingPathComponent("up"), to: base)
        let indexer = try await builtIndexer()

        XCTAssertEqual(relativePaths(indexer, [
            "again", "again/inside.txt", "self", "self/real/inside.txt", "up", "up/outside/nested/deep.txt",
        ]), [])
    }

    func testEachTargetIsWalkedOnceAndLoopsEnd() async throws {
        try link(root.appendingPathComponent("a"), to: outside)
        try link(root.appendingPathComponent("b"), to: outside)
        try link(outside.appendingPathComponent("loop"), to: outside)
        let indexer = try await builtIndexer()

        XCTAssertEqual(relativePaths(indexer, [
            "a/nested/deep.txt", "b/nested/deep.txt", "a/loop/nested/deep.txt",
        ]), ["a/nested/deep.txt"])
    }

    func testWhatLinksAddIsCapped() async throws {
        for number in 0 ..< 20 {
            try makeFile(outside.appendingPathComponent("many/\(number).txt"))
        }
        try link(root.appendingPathComponent("linked"), to: outside)
        let previous = IDEPaletteFileIndexer.linkedItemLimit
        IDEPaletteFileIndexer.linkedItemLimit = 5
        defer { IDEPaletteFileIndexer.linkedItemLimit = previous }
        let indexer = try await builtIndexer()

        let linked = (0 ..< 20).map { "linked/many/\($0).txt" } + ["linked/nested/deep.txt"]
        XCTAssertLessThanOrEqual(relativePaths(indexer, linked).count, 5)
    }

    func testALinkAddedWhileOpenIsIndexed() async throws {
        let indexer = try await builtIndexer()
        try link(root.appendingPathComponent("linked"), to: outside)
        var batch = IDEProjectWatcher.Batch()
        batch.paths = [path("linked")]
        indexer.handle(batch)
        try await wait { indexer.index.entry(forPath: self.path("linked/nested/deep.txt")) != nil }
    }

    func testBrokenLinkAndFileLinkStayFiles() async throws {
        try link(root.appendingPathComponent("broken"), to: base.appendingPathComponent("missing"))
        try link(root.appendingPathComponent("file-link"), to: root.appendingPathComponent("real/inside.txt"))
        let indexer = try await builtIndexer()
        XCTAssertEqual(relativePaths(indexer, ["broken", "file-link"]), ["broken", "file-link"])
    }
}
