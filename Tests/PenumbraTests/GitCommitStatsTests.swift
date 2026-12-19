import XCTest
@testable import GitIntelligence

final class GitNumstatParserTests: XCTestCase {
    func testPlainAndBinaryAndRenamedEntries() {
        let output = "3\t1\ta.txt\0-\t-\timg.png\00\t0\t\0old name.txt\0new name.txt\0"
        let stats = GitNumstatParser.parse(output)
        XCTAssertEqual(stats["a.txt"]?.additions, 3)
        XCTAssertEqual(stats["a.txt"]?.deletions, 1)
        XCTAssertNil(stats["img.png"]?.additions, "a binary file has no line counts")
        XCTAssertNotNil(stats["img.png"])
        XCTAssertEqual(stats["new name.txt"]?.additions, 0)
        XCTAssertNil(stats["old name.txt"])
    }

    func testEmptyOutputIsNoFiles() {
        XCTAssertTrue(GitNumstatParser.parse("").isEmpty)
    }

    func testAPathWithATabKeepsItsWholeName() {
        let stats = GitNumstatParser.parse("2\t0\ta\tb.txt\0")
        XCTAssertEqual(stats["a\tb.txt"]?.additions, 2)
    }
}

final class GitCommitStatsIntegrationTests: XCTestCase {
    private var directory: URL!
    private var repo: GitRepository!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-stats-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
        let found = await GitRepository.discover(from: directory)
        repo = try XCTUnwrap(found)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func write(_ name: String, _ text: String) throws {
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func commit(_ message: String) async throws -> String {
        _ = try await runner.run(["add", "-A"], in: directory)
        _ = try await runner.run(["commit", "-q", "-m", message], in: directory)
        return try await runner.run(["rev-parse", "HEAD"], in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testStatsCountAddedAndRemovedLinesPerFileIncludingRenamesAndBinaries() async throws {
        try write("keep.txt", "1\n2\n3\n")
        try write("rename-me.txt", String(repeating: "same line\n", count: 20))
        _ = try await commit("first")

        try write("keep.txt", "1\nTWO\n3\n4\n")
        _ = try await runner.run(["mv", "rename-me.txt", "renamed.txt"], in: directory)
        try Data([0, 1, 2, 255, 0]).write(to: directory.appendingPathComponent("blob.bin"))
        let hash = try await commit("second")

        let stats = try await repo.commitChangesWithStats(hash: hash)
        let byPath = Dictionary(uniqueKeysWithValues: stats.map { ($0.file.path, $0) })
        XCTAssertEqual(byPath["keep.txt"]?.additions, 2)
        XCTAssertEqual(byPath["keep.txt"]?.deletions, 1)
        XCTAssertEqual(byPath["renamed.txt"]?.file.status, "R")
        XCTAssertEqual(byPath["renamed.txt"]?.file.oldPath, "rename-me.txt")
        XCTAssertEqual(byPath["renamed.txt"]?.additions, 0)
        XCTAssertNil(byPath["blob.bin"]?.additions)
        let plain = try await repo.commitChanges(hash: hash)
        XCTAssertEqual(stats.map(\.file), plain, "same files in the same order")
    }

    func testTheRootCommitIsStatted() async throws {
        try write("a.txt", "x\ny\n")
        let hash = try await commit("root")
        let stats = try await repo.commitChangesWithStats(hash: hash)
        XCTAssertEqual(stats.map(\.file.path), ["a.txt"])
        XCTAssertEqual(stats.first?.additions, 2)
    }

    func testCommitCountForAllHeadAndABranch() async throws {
        try write("a.txt", "1\n")
        _ = try await commit("one")
        _ = try await runner.run(["switch", "-q", "-c", "side"], in: directory)
        try write("b.txt", "2\n")
        _ = try await commit("two")
        _ = try await runner.run(["switch", "-q", "main"], in: directory)
        let all = try await repo.commitCount(scope: .all)
        let head = try await repo.commitCount(scope: .head)
        let side = try await repo.commitCount(scope: .branch("side"))
        XCTAssertEqual(all, 2)
        XCTAssertEqual(head, 1)
        XCTAssertEqual(side, 2)
    }
}
