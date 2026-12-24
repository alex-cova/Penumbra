import Foundation
@testable import GitIntelligence
import XCTest

/// Uncommitted work around git commands that are cancelled or fail half way: it ends up back in the
/// working tree, or in a stash the user is told about. Real git, disposable repositories.
final class GitInterruptionTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var directory: URL!
    private var root: URL!
    private var repo: GitRepository!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("git-interrupted-\(UUID().uuidString)")
        root = directory.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await git(["init", "-q", "-b", "main"])
        try await git(["config", "user.name", "Test"])
        try await git(["config", "user.email", "test@example.invalid"])
        try await git(["config", "commit.gpgsign", "false"])
        repo = GitRepository(root: root)
        try write("a.txt", "one\n")
        try write("b.txt", "one\n")
        try await git(["add", "-A"])
        try await git(["commit", "-qm", "one"])
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Smart checkout and merge

    func testCancellingASmartOperationPutsTheChangesBack() async throws {
        try write("a.txt", "edited\n")
        let started = expectation(description: "the operation runs")
        let task = Task { [repo] in
            try await repo!.preservingLocalChanges {
                started.fulfill()
                try await Task.sleep(for: .seconds(30))
                return ""
            }
        }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        _ = try? await task.value

        XCTAssertEqual(try read("a.txt"), "edited\n")
        let left = try await repo.stashes()
        XCTAssertEqual(left, [])
    }

    func testChangesThatCannotBePutBackAreReportedAsStashed() async throws {
        try write("a.txt", "edited\n")
        try write("new.txt", "mine\n")
        do {
            _ = try await repo.preservingLocalChanges { [root] in
                try "in the way\n".write(to: root!.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
                throw GitError.invalidRequest("refused")
            }
            XCTFail("the operation failed")
        } catch {
            let message = try XCTUnwrap((error as? GitError)?.errorDescription)
            XCTAssertTrue(message.contains("refused"), message)
            XCTAssertTrue(message.contains("stash"), message)
        }
        let left = try await repo.stashes()
        XCTAssertEqual(left.count, 1)
    }

    /// The merge itself stopped on conflicts: the changes cannot go back on top of them, and saying they
    /// conflict sends the user looking for them in files that do not hold them.
    func testAMergeThatStopsKeepsTheChangesInTheStash() async throws {
        try await git(["switch", "-qc", "feature"])
        try write("a.txt", "feature\n")
        try await git(["commit", "-qam", "feature"])
        try await git(["switch", "-q", "main"])
        try write("a.txt", "main\n")
        try await git(["commit", "-qam", "main"])
        try write("b.txt", "edited\n")

        let (_, outcome) = try await repo.preservingLocalChanges { [repo] in
            try await repo!.merge("feature").report
        }
        XCTAssertEqual(outcome, .keptInStash)
        let left = try await repo.stashes()
        XCTAssertEqual(left.count, 1)
    }

    func testAStashMadeDuringTheOperationIsNotTheOnePutBack() async throws {
        try write("a.txt", "edited\n")
        let (_, outcome) = try await repo.preservingLocalChanges { [root] in
            try "other\n".write(to: root!.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
            _ = try await SystemGitRunner().run(["stash", "push", "-m", "someone else's"], in: root!)
            return ""
        }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(try read("a.txt"), "edited\n")
        XCTAssertEqual(try read("b.txt"), "one\n")
        let left = try await repo.stashes()
        XCTAssertEqual(left.map(\.title), ["someone else's"])
    }

    // MARK: Update

    /// Cancel (or closing the window) while an update is already merging. Git was stopped between
    /// setting the changes aside and putting them back, which leaves them where no list shows them.
    func testCancellingAnUpdateThatIsMergingKeepsTheChanges() async throws {
        let remote = directory.appendingPathComponent("remote.git")
        try await git(["clone", "-q", "--bare", root.path, remote.path])
        try await git(["remote", "add", "origin", remote.path])
        try await git(["fetch", "-q"])
        try await git(["branch", "-q", "--set-upstream-to=origin/main"])
        try await git(["commit", "-q", "--allow-empty", "-m", "ours"])
        let other = directory.appendingPathComponent("other")
        try await git(["clone", "-q", remote.path, other.path])
        for index in 0..<40 { try "x\n".write(to: other.appendingPathComponent("f\(index)"), atomically: true, encoding: .utf8) }
        for args in [["add", "-A"], ["-c", "user.name=O", "-c", "user.email=o@example.invalid", "commit", "-qm", "theirs"], ["push", "-q"]] {
            _ = try await SystemGitRunner().run(args, in: other)
        }
        let marker = directory.appendingPathComponent("merging")
        let hook = root.appendingPathComponent(".git/hooks/pre-merge-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\ntouch '\(marker.path)'\nsleep 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try write("a.txt", "edited\n")

        let task = Task { [repo] in try await repo!.pull(strategy: .merge, autostash: true) }
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        _ = try? await task.value
        try await Task.sleep(for: .seconds(2))

        XCTAssertEqual(try read("a.txt"), "edited\n")
        XCTAssertNil(repo.state().operation)
    }

    // MARK: Helpers

    private func git(_ args: [String]) async throws {
        _ = try await SystemGitRunner().run(args, in: root)
    }

    private func write(_ name: String, _ text: String) throws {
        try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }
}
