import XCTest
@testable import GitIntelligence

final class GitCommitGraphTests: XCTestCase {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-cg-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"], ["config", "gc.auto", "0"]] {
            _ = try await runner.run(args, in: directory)
        }
        for i in 1...5 { _ = try await runner.run(["commit", "-q", "--allow-empty", "-m", "c\(i)"], in: directory) }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func repo() async throws -> GitRepository {
        let found = await GitRepository.discover(from: directory)
        return try XCTUnwrap(found)
    }

    func testASmallRepositoryIsLeftAlone() async throws {
        let repo = try await repo()
        let outcome = await repo.ensureCommitGraph(minimumCommits: 20_000)
        XCTAssertEqual(outcome, .tooSmall(commits: 5))
        let has = await repo.hasCommitGraph()
        XCTAssertFalse(has, "nothing is written below the threshold")
    }

    func testALargeEnoughRepositoryGetsOneOnceAndGitReadsIt() async throws {
        let repo = try await repo()
        let first = await repo.ensureCommitGraph(minimumCommits: 3)
        XCTAssertEqual(first, .written(commits: 5))
        let has = await repo.hasCommitGraph()
        XCTAssertTrue(has)
        let again = await repo.ensureCommitGraph(minimumCommits: 3)
        XCTAssertEqual(again, .alreadyPresent, "written once, not on every open")
        let verify = try await runner.run(["commit-graph", "verify"], in: directory)
        XCTAssertNotNil(verify)
        // It is not a reference: nothing a push or `branch -a` could show.
        let refs = try await runner.run(["for-each-ref"], in: directory).text
        XCTAssertFalse(refs.contains("commit-graph"))
        // The history reads the same with it.
        let log = try await repo.log(limit: 10)
        XCTAssertEqual(log.count, 5)
    }

    func testTheUsersOwnSwitchIsRespected() async throws {
        _ = try await runner.run(["config", "core.commitGraph", "false"], in: directory)
        let repo = try await repo()
        let outcome = await repo.ensureCommitGraph(minimumCommits: 1)
        XCTAssertEqual(outcome, .disabledByConfig)
        let has = await repo.hasCommitGraph()
        XCTAssertFalse(has)
    }

    func testAShallowCloneAndAnOperationInProgressAreSkipped() async throws {
        let clone = directory.deletingLastPathComponent().appendingPathComponent("git-cg-shallow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: clone) }
        _ = try await runner.run(["clone", "-q", "--depth", "1", "file://" + directory.path, clone.path], in: directory)
        let found = await GitRepository.discover(from: clone)
        let shallow = try XCTUnwrap(found)
        let outcome = await shallow.ensureCommitGraph(minimumCommits: 1)
        XCTAssertEqual(outcome, .shallow)

        try "x".write(to: directory.appendingPathComponent(".git/MERGE_HEAD"), atomically: true, encoding: .utf8)
        let head = try await runner.run(["rev-parse", "HEAD"], in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
        try (head + "\n").write(to: directory.appendingPathComponent(".git/MERGE_HEAD"), atomically: true, encoding: .utf8)
        let repo = try await repo()
        let busy = await repo.ensureCommitGraph(minimumCommits: 1)
        XCTAssertEqual(busy, .operationInProgress)
    }
}
