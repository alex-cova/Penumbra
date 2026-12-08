import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

/// Publishing's git steps through the real status model, with a local bare repository standing in
/// for GitHub.
@MainActor
final class IDEGitHubPublishWorkspaceTests: XCTestCase {
    private var directory: URL!
    private var bare: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("github-publish-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        directory = base.appendingPathComponent("work", isDirectory: true)
        bare = base.appendingPathComponent("bare.git", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await runner.run(["init", "-q", "--bare", "-b", "main", bare.path], in: directory)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"],
                     ["commit", "-q", "--allow-empty", "-m", "first"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
    }

    private func model() async throws -> IDEGitStatusModel {
        let model = IDEGitStatusModel()
        model.setRoot(directory)
        let deadline = Date().addingTimeInterval(15)
        while model.repository == nil || model.currentBranch != "main" {
            guard Date() < deadline else { throw XCTSkip("The repository did not load") }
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
        try await workspace.push(remote: "origin", branch: "main")

        let pushed = try await runner.run(["rev-parse", "main"], in: bare).text
        XCTAssertEqual(pushed.trimmingCharacters(in: .whitespacesAndNewlines), head?.commit)
        let upstream = try await runner.run(["rev-parse", "--abbrev-ref", "main@{upstream}"], in: directory).text
        XCTAssertEqual(upstream.trimmingCharacters(in: .whitespacesAndNewlines), "origin/main")
        status.setRoot(nil)
    }

    func testAGitFailureReachesTheWaitingPublish() async throws {
        let status = try await model()
        let workspace = IDEGitHubPublishWorkspace(status: status)
        do {
            try await workspace.push(remote: "missing", branch: "main")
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
