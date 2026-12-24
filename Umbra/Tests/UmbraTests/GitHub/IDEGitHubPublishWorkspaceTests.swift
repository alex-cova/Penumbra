import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

/// Publishing's git steps through the real status model, with a local bare repository standing in
/// for GitHub.
@MainActor
final class IDEGitHubPublishWorkspaceTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var bare: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        let (directory, bare): (URL, URL) = try await MainActor.run {
            try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("github-publish-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            let directory = base.appendingPathComponent("work", isDirectory: true)
            let bare = base.appendingPathComponent("bare.git", isDirectory: true)
            self.directory = directory
            self.bare = bare
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return (directory, bare)
        }
        let runner = SystemGitRunner()
        _ = try await runner.run(["init", "-q", "--bare", "-b", "main", bare.path], in: directory)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"],
                     ["commit", "-q", "--allow-empty", "-m", "first"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            if let directory { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        }
    }

    private func model() async throws -> IDEGitStatusModel {
        let model = IDEGitStatusModel()
        model.setRoot(directory)
        let deadline = Date().addingTimeInterval(15)
        while model.repository == nil || model.currentBranch != "main" {
            guard Date() < deadline else { throw TestFailure("The repository did not load") }
            try await Task.sleep(for: .milliseconds(50))
        }
        return model
    }

    func testAddsTheRemoteAndPushesWithUpstream() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        let head = await workspace.head()
        XCTAssertEqual(head?.branch, "main")
        XCTAssertEqual(head?.commitCount, 1)

        try await workspace.addRemote(name: "origin", url: bare.path)
        let approved = try XCTUnwrap(head?.commit)
        try await workspace.push(remote: "origin", branch: "main", commit: approved, destinations: [bare.path])

        let pushed = try await runner.run(["rev-parse", "main"], in: bare).text
        XCTAssertEqual(pushed.trimmingCharacters(in: .whitespacesAndNewlines), head?.commit)
        let upstream = try await runner.run(["rev-parse", "--abbrev-ref", "main@{upstream}"], in: directory).text
        XCTAssertEqual(upstream.trimmingCharacters(in: .whitespacesAndNewlines), "origin/main")
        status.setRoot(nil)
    }

    func testACommitMadeAfterTheConfirmationIsNotPushed() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        let head = await workspace.head()
        let approved = try XCTUnwrap(head?.commit)
        try await workspace.addRemote(name: "origin", url: bare.path)
        _ = try await runner.run(["commit", "-q", "--allow-empty", "-m", "not confirmed"], in: directory)

        try await workspace.push(remote: "origin", branch: "main", commit: approved, destinations: [bare.path])

        let pushed = try await runner.run(["rev-parse", "main"], in: bare).text
        XCTAssertEqual(pushed.trimmingCharacters(in: .whitespacesAndNewlines), approved)
        let upstream = try await runner.run(["rev-parse", "--abbrev-ref", "main@{upstream}"], in: directory).text
        XCTAssertEqual(upstream.trimmingCharacters(in: .whitespacesAndNewlines), "origin/main")
        status.setRoot(nil)
    }

    func testPushAddressesIncludeEveryConfiguredAndRewrittenOne() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        try await workspace.addRemote(name: "origin", url: "https://github.com/o/r.git")
        _ = try await runner.run(["config", "url.git@elsewhere.example:.pushInsteadOf", "https://github.com/"], in: directory)
        var addresses = try await workspace.pushURLs(remote: "origin")
        XCTAssertEqual(addresses, ["git@elsewhere.example:o/r.git"])

        _ = try await runner.run(["config", "--add", "remote.origin.pushurl", bare.path], in: directory)
        _ = try await runner.run(["config", "--add", "remote.origin.pushurl", "/tmp/second.git"], in: directory)
        addresses = try await workspace.pushURLs(remote: "origin")
        XCTAssertEqual(addresses, [bare.path, "/tmp/second.git"])
        status.setRoot(nil)
    }

    func testAnAddressChangedAfterTheCheckStopsThePush() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        let head = await workspace.head()
        let approved = try XCTUnwrap(head?.commit)
        try await workspace.addRemote(name: "origin", url: bare.path)
        let other = bare.deletingLastPathComponent().appendingPathComponent("other.git")
        _ = try await runner.run(["init", "-q", "--bare", other.path], in: directory)
        _ = try await runner.run(["config", "remote.origin.pushurl", other.path], in: directory)

        do {
            try await workspace.push(remote: "origin", branch: "main", commit: approved, destinations: [bare.path])
            XCTFail("Expected the push to be refused")
        } catch is GitHubPublishError {
        }

        for repository in [bare!, other] {
            let refs = try await runner.run(["for-each-ref"], in: repository).text
            XCTAssertEqual(refs, "", repository.lastPathComponent)
        }
        status.setRoot(nil)
    }

    func testAGitFailureReachesTheWaitingPublish() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        do {
            try await workspace.push(remote: "missing", branch: "main", commit: "HEAD", destinations: [bare.path])
            XCTFail("Expected the push to fail")
        } catch let error as GitHubPublishError {
            guard case .git(let message) = error else { return XCTFail("Unexpected error \(error)") }
            XCTAssertFalse(message.isEmpty)
        }
        status.setRoot(nil)
    }

    func testAClosedProjectEndsTheWaitAsCancelled() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        status.setRoot(nil)
        do {
            try await workspace.addRemote(name: "origin", url: bare.path)
            XCTFail("Expected a cancellation")
        } catch is CancellationError {
        }
    }
}
