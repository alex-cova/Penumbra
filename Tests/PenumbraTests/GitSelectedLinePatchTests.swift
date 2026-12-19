import XCTest
@testable import GitIntelligence

/// Staging and unstaging some of a change's lines: the patch is pure, and `applyHunk` applies it.
final class GitSelectedLinePatchTests: XCTestCase {
    private func lines(_ text: String) -> [String] {
        GitRepository.splitLines(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    func testStagingOneAddedLineKeepsTheRemovedOnesAndOmitsTheRestOfTheAdded() throws {
        let patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .stage, removed: lines("b\nc\n"), added: lines("B\nC\nX\n"),
            selectedRemoved: [], selectedAdded: [1], indexStart: 1, regionEndsFile: false
        )
        XCTAssertTrue(patch.contains("@@ -3,0 +4,1 @@\n+C\n"), patch)
        let hunk = try XCTUnwrap(GitZeroContextHunk.parse(patch))
        XCTAssertEqual(hunk.oldCount, 0)
        XCTAssertEqual(hunk.added.map { String(decoding: $0, as: UTF8.self) }, ["C\n"])
    }

    func testStagingARemovalAndItsReplacementTogether() throws {
        let patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .stage, removed: lines("b\nc\n"), added: lines("B\nC\n"),
            selectedRemoved: [0], selectedAdded: [0], indexStart: 1, regionEndsFile: false
        )
        // b is replaced by B and c stays, so the region `b c` becomes `c B`.
        let hunk = try XCTUnwrap(GitZeroContextHunk.parse(patch))
        XCTAssertEqual(hunk.removed.map { String(decoding: $0, as: UTF8.self) }, ["b\n", "c\n"])
        XCTAssertEqual(hunk.added.map { String(decoding: $0, as: UTF8.self) }, ["c\n", "B\n"])
        XCTAssertEqual(hunk.oldStart, 2)
    }

    func testUnstagingKeepsWhatWasNotSelected() throws {
        // HEAD: b c; index: B C X. Unstaging X alone removes it from the index.
        let patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .unstage, removed: lines("b\nc\n"), added: lines("B\nC\nX\n"),
            selectedRemoved: [], selectedAdded: [2], indexStart: 1, regionEndsFile: false
        )
        let hunk = try XCTUnwrap(GitZeroContextHunk.parse(patch))
        XCTAssertEqual(hunk.removed.map { String(decoding: $0, as: UTF8.self) }, ["X\n"])
        XCTAssertEqual(hunk.added, [])
        XCTAssertEqual(hunk.oldStart, 4)
    }

    func testAnEmptyOrOutOfRangeSelectionIsRefused() {
        func attempt(_ removed: Set<Int>, _ added: Set<Int>) -> Bool {
            (try? GitSelectedLinePatch.patch(
                path: "f", direction: .stage, removed: ["a\n"], added: ["b\n"],
                selectedRemoved: removed, selectedAdded: added, indexStart: 0, regionEndsFile: true
            )) != nil
        }
        XCTAssertFalse(attempt([], []))
        XCTAssertFalse(attempt([3], []))
        XCTAssertTrue(attempt([0], [0]))
    }

    func testALineWithoutALineBreakMayOnlyEndTheFile() throws {
        // The index ends in "a" (no break); staging just the added "b" would glue them: "ab".
        XCTAssertThrowsError(try GitSelectedLinePatch.patch(
            path: "f", direction: .stage, removed: ["a"], added: ["a\n", "b\n"],
            selectedRemoved: [], selectedAdded: [1], indexStart: 0, regionEndsFile: true
        ))
        // Replacing it whole is fine and carries git's marker.
        let patch = try GitSelectedLinePatch.patch(
            path: "f", direction: .stage, removed: ["a"], added: ["a\n", "b"],
            selectedRemoved: [0], selectedAdded: [0, 1], indexStart: 0, regionEndsFile: true
        )
        XCTAssertTrue(patch.contains("-a\n\\ No newline at end of file\n+a\n+b\n\\ No newline at end of file\n"), patch)
        XCTAssertNotNil(GitZeroContextHunk.parse(patch))
    }

    func testHeaderNamesAreQuotedLikeGit() throws {
        let patch = try GitSelectedLinePatch.patch(
            path: "tab\tname.txt", direction: .stage, removed: [], added: ["x\n"],
            selectedRemoved: [], selectedAdded: [0], indexStart: 0, regionEndsFile: true
        )
        XCTAssertTrue(patch.hasPrefix("diff --git \"a/tab\\tname.txt\" \"b/tab\\tname.txt\"\n"))
    }
}

/// The patches against a real index.
final class GitSelectedLineIntegrationTests: XCTestCase {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-lines-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"], ["config", "core.autocrlf", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func commit(_ name: String, _ text: String) async throws {
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "--", name], in: directory)
        _ = try await runner.run(["commit", "-qm", "add \(name)"], in: directory)
    }

    private func index(_ name: String) async throws -> String {
        try await runner.run(["show", ":\(name)"], in: directory).text
    }

    private func lines(_ text: String) -> [String] {
        GitRepository.splitLines(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    func testStagingSomeLinesOfAMixedChangeThenTheRest() async throws {
        try await commit("f.txt", "a\nb\nc\nd\n")
        let work = "a\nB\nC\nX\nd\n"
        try work.write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let found = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(found)

        // Stage B and X only; C stays unstaged.
        var blob = await repo.indexBlobID("f.txt")
        var patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .stage, removed: lines("b\nc\n"), added: lines("B\nC\nX\n"),
            selectedRemoved: [0], selectedAdded: [0, 2], indexStart: 1, regionEndsFile: false
        )
        try await repo.applyHunk(GitHunkApply(relativePath: "f.txt", baseBlobID: blob, patch: patch, reverse: false))
        let staged = try await index("f.txt")
        XCTAssertEqual(staged, "a\nc\nB\nX\nd\n")

        // What `git diff --cached` shows is exactly the lines picked.
        let cached = try await runner.run(["diff", "--cached", "--unified=0"], in: directory).text
        XCTAssertTrue(cached.contains("-b\n"), cached)
        XCTAssertTrue(cached.contains("+B\n"), cached)
        XCTAssertFalse(cached.contains("+C"), cached)

        // Unstage X again: HEAD↔index is now `b c` → `c B X`, with X the third added line.
        blob = await repo.indexBlobID("f.txt")
        patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .unstage, removed: lines("b\nc\n"), added: lines("c\nB\nX\n"),
            selectedRemoved: [], selectedAdded: [2], indexStart: 1, regionEndsFile: false
        )
        try await repo.applyHunk(GitHunkApply(relativePath: "f.txt", baseBlobID: blob, patch: patch, reverse: false))
        let afterUnstage = try await index("f.txt")
        XCTAssertEqual(afterUnstage, "a\nc\nB\nd\n")
        // The working tree was never touched.
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("f.txt"), encoding: .utf8), work)
    }

    func testAStaleIndexIsRefused() async throws {
        try await commit("f.txt", "a\nb\n")
        let found = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(found)
        let blob = await repo.indexBlobID("f.txt")
        try "a\nb\nz\n".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "f.txt"], in: directory)
        let patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .stage, removed: ["b\n"], added: ["B\n"],
            selectedRemoved: [0], selectedAdded: [0], indexStart: 1, regionEndsFile: false
        )
        do {
            try await repo.applyHunk(GitHunkApply(relativePath: "f.txt", baseBlobID: blob, patch: patch, reverse: false))
            XCTFail("a stale blob id must be refused")
        } catch {
            XCTAssertTrue("\(error)".contains("changed") || "\(error)".contains("Refresh"), "\(error)")
        }
    }

    func testTheFileEndingWithoutALineBreakStagesAsAWhole() async throws {
        try "a\nb".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "f.txt"], in: directory)
        _ = try await runner.run(["commit", "-qm", "x"], in: directory)
        try "a\nb\nc".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let found = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(found)
        let blob = await repo.indexBlobID("f.txt")
        let patch = try GitSelectedLinePatch.patch(
            path: "f.txt", direction: .stage, removed: ["b"], added: ["b\n", "c"],
            selectedRemoved: [0], selectedAdded: [0, 1], indexStart: 1, regionEndsFile: true
        )
        try await repo.applyHunk(GitHunkApply(relativePath: "f.txt", baseBlobID: blob, patch: patch, reverse: false))
        let result = try await index("f.txt")
        XCTAssertEqual(result, "a\nb\nc")
    }
}
