import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

/// The shared commit-details cache, against a real scratch repository.
final class IDEGitCommitDetailsLoaderTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-details-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func commit(_ name: String, _ text: String, _ message: String) async throws -> String {
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", name], in: directory)
        _ = try await runner.run(["commit", "-q", "-m", message], in: directory)
        return try await runner.run(["rev-parse", "HEAD"], in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testASecondReadComesFromTheCacheWithoutGit() async throws {
        let hash = try await commit("a.txt", "one\n", "add a")
        let loader = IDEGitCommitDetailsLoader()
        XCTAssertNil(loader.cached(root: directory, hash: hash, filePath: nil))

        let first = await loader.details(root: directory, existing: nil, hash: hash, filePath: nil)
        XCTAssertEqual(first.files.map(\.path), ["a.txt"])
        XCTAssertTrue(first.text.contains("add a"))

        // Gone from disk, still answered: nothing asked git.
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".git"))
        XCTAssertEqual(loader.cached(root: directory, hash: hash, filePath: nil), first)
        let second = await loader.details(root: directory, existing: nil, hash: hash, filePath: nil)
        XCTAssertEqual(second, first)
    }

    func testTheCacheIsBoundedAndDropsTheLeastRecentlyUsed() async throws {
        let first = try await commit("a.txt", "1\n", "one")
        let second = try await commit("b.txt", "1\n", "two")
        let third = try await commit("c.txt", "1\n", "three")
        let loader = IDEGitCommitDetailsLoader(capacity: 2)
        _ = await loader.details(root: directory, existing: nil, hash: first, filePath: nil)
        _ = await loader.details(root: directory, existing: nil, hash: second, filePath: nil)
        // Reading `first` again makes `second` the oldest.
        XCTAssertNotNil(loader.cached(root: directory, hash: first, filePath: nil))
        _ = await loader.details(root: directory, existing: nil, hash: third, filePath: nil)

        XCTAssertEqual(loader.cachedCount, 2)
        XCTAssertNil(loader.cached(root: directory, hash: second, filePath: nil))
        XCTAssertNotNil(loader.cached(root: directory, hash: first, filePath: nil))
        XCTAssertNotNil(loader.cached(root: directory, hash: third, filePath: nil))
    }

    func testAFailedReadIsNotRemembered() async throws {
        let loader = IDEGitCommitDetailsLoader()
        let bogus = String(repeating: "0", count: 40)
        let failed = await loader.details(root: directory, existing: nil, hash: bogus, filePath: nil)
        XCTAssertEqual(failed.text, IDEGitCommitDetailsLoader.failureText)
        XCTAssertEqual(loader.cachedCount, 0)
    }

    func testTheFileFilterIsPartOfTheKey() async throws {
        _ = try await commit("a.txt", "1\n", "add a")
        try "1\n2\n".write(to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "x\n".write(to: directory.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "."], in: directory)
        _ = try await runner.run(["commit", "-q", "-m", "both"], in: directory)
        let hash = try await runner.run(["rev-parse", "HEAD"], in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)

        let loader = IDEGitCommitDetailsLoader()
        let whole = await loader.details(root: directory, existing: nil, hash: hash, filePath: nil)
        let one = await loader.details(root: directory, existing: nil, hash: hash, filePath: "a.txt")
        XCTAssertTrue(whole.text.contains("b.txt"))
        XCTAssertFalse(one.text.contains("b.txt"))
        XCTAssertEqual(loader.cachedCount, 2)
    }

    func testContainingBranchesAreForgottenWhenRefsMove() async throws {
        let hash = try await commit("a.txt", "1\n", "add a")
        let loader = IDEGitCommitDetailsLoader()
        let before = await loader.branches(root: directory, existing: nil, hash: hash)
        XCTAssertTrue(before.contains("main"))

        _ = try await runner.run(["branch", "feature", hash], in: directory)
        let stale = await loader.branches(root: directory, existing: nil, hash: hash)
        XCTAssertEqual(stale, before, "refs have not been reported as moved, so the answer stands")

        loader.invalidateBranches()
        let fresh = await loader.branches(root: directory, existing: nil, hash: hash)
        XCTAssertTrue(fresh.contains("feature"))
    }
}
