import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

/// A Git action names the entry the user picked. Following a symlink on the way to the repository
/// path made Discard and Stage act on the link's target, which lost the target's uncommitted work.
@MainActor
final class IDEGitSymlinkEntryTests: XCTestCase, @unchecked Sendable {
    private var base: URL!
    private var root: URL!
    private var workspace: IDEWorkspace!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try await MainActor.run {
            try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
            IDEWorkspace.isSessionPersistenceEnabled = false
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("git-entry-\(UUID().uuidString)", isDirectory: true)
            root = base.appendingPathComponent("repo", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"]] {
            try await git(args)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.windowWillClose()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            if let base { try? FileManager.default.removeItem(at: base) }
        }
    }

    // MARK: - Actions

    func testDiscardingASymlinkRestoresTheLinkAndKeepsTheTargetsUncommittedWork() async throws {
        try await commitRepointedLink()
        try await openWorkspace(changes: ["link.txt", "notes.txt"])

        try await discard("link.txt")

        XCTAssertEqual(try destination(of: "link.txt"), "real.txt")
        XCTAssertEqual(try read("notes.txt"), "committed\nuncommitted\n")
    }

    func testStagingAndUnstagingASymlinkLeaveItsTargetAlone() async throws {
        try await commitRepointedLink()
        try await openWorkspace(changes: ["link.txt", "notes.txt"])

        workspace.gitStatus.stage(path: try change("link.txt").path)
        try await waitUntil("link.txt staged") { self.workspace.gitStatus.changes.contains { $0.relativePath == "link.txt" && $0.indexCode == "M" } }
        let staged = try await stagedPaths()
        XCTAssertEqual(staged, ["link.txt"])

        try await git(["add", "notes.txt"])
        workspace.gitStatus.unstage(paths: [try change("link.txt").path])
        try await waitUntil("link.txt unstaged") { !self.workspace.gitStatus.changes.contains { $0.relativePath == "link.txt" && $0.indexCode == "M" } }
        let remaining = try await stagedPaths()
        XCTAssertEqual(remaining, ["notes.txt"])
    }

    func testDiscardingASymlinkThatPointsOutOfTheRepositoryRestoresIt() async throws {
        let outside = base.appendingPathComponent("outside.txt")
        try "outside\n".write(to: outside, atomically: true, encoding: .utf8)
        try write("real.txt", "real\n")
        try link("link.txt", to: "real.txt")
        try await commitAll()
        try link("link.txt", to: outside.path)
        try await openWorkspace(changes: ["link.txt"])

        try await discard("link.txt")

        XCTAssertEqual(try destination(of: "link.txt"), "real.txt")
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside\n")
    }

    /// The tracked folder became a link to another tracked folder that holds a file of the same name.
    func testDiscardingAFileUnderAFolderReplacedByALinkLeavesTheLinkedFolderAlone() async throws {
        try write("dir/a.txt", "dir\n")
        try write("other/a.txt", "other\n")
        try await commitAll()
        try FileManager.default.removeItem(at: url("dir"))
        try link("dir", to: "other")
        try write("other/a.txt", "other\nuncommitted\n")
        try await openWorkspace(changes: ["dir", "dir/a.txt", "other/a.txt"])

        try await discard("dir/a.txt")

        XCTAssertEqual(try read("other/a.txt"), "other\nuncommitted\n")
        XCTAssertEqual(try read("dir/a.txt"), "dir\n")
    }

    // MARK: - Path spellings

    func testEveryWayToTheRepositoryNamesTheSameEntry() async throws {
        try write("real.txt", "real\n")
        try write("src/code.txt", "code\n")
        try link("link.txt", to: "real.txt")
        try await commitAll()
        try await openWorkspace(changes: [])
        let toRoot = base.appendingPathComponent("to-root")
        try FileManager.default.createSymbolicLink(at: toRoot, withDestinationURL: root)
        let toSrc = base.appendingPathComponent("to-src")
        try FileManager.default.createSymbolicLink(at: toSrc, withDestinationURL: url("src"))
        let status = workspace.gitStatus
        let gitRoot = try XCTUnwrap(status.repositoryRootPath)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let physical = try XCTUnwrap(realpath(root.path, &buffer).map { String(cString: $0) })
        XCTAssertNotEqual(physical, gitRoot, "the temporary folder must have two spellings")

        for spelling in [gitRoot, physical, toRoot.path] {
            XCTAssertEqual(status.repositoryRelativePath(for: spelling), ".", spelling)
            XCTAssertEqual(status.repositoryRelativePath(for: spelling + "/link.txt"), "link.txt", spelling)
            XCTAssertEqual(status.repositoryRelativePath(for: spelling + "/src/code.txt"), "src/code.txt", spelling)
            XCTAssertEqual(status.repositoryRelativePath(for: spelling + "/gone/deleted.txt"), "gone/deleted.txt", spelling)
        }
        XCTAssertEqual(status.repositoryRelativePath(for: toSrc.path + "/code.txt"), "src/code.txt")
        XCTAssertNil(status.repositoryRelativePath(for: base.appendingPathComponent("elsewhere.txt").path))
    }

    // MARK: - Fixture

    private func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    private func git(_ args: [String]) async throws { _ = try await runner.run(args, in: root) }

    private func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url(path), atomically: true, encoding: .utf8)
    }

    private func read(_ path: String) throws -> String { try String(contentsOf: url(path), encoding: .utf8) }

    private func link(_ path: String, to destination: String) throws {
        try? FileManager.default.removeItem(at: url(path))
        try FileManager.default.createSymbolicLink(atPath: url(path).path, withDestinationPath: destination)
    }

    private func destination(of path: String) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: url(path).path)
    }

    private func commitAll() async throws {
        try await git(["add", "-A"])
        try await git(["commit", "-qm", "base"])
    }

    /// `link.txt` is repointed at `notes.txt`, which has an uncommitted line of its own.
    private func commitRepointedLink() async throws {
        try write("real.txt", "real\n")
        try write("notes.txt", "committed\n")
        try link("link.txt", to: "real.txt")
        try await commitAll()
        try link("link.txt", to: "notes.txt")
        try write("notes.txt", "committed\nuncommitted\n")
    }

    private func openWorkspace(changes expected: Set<String>) async throws {
        workspace = IDEWorkspace()
        workspace.bootstrap()
        workspace.openProjectFolder(root)
        try await waitUntil("git state") {
            self.workspace.gitStatus.workspaceSnapshot != nil
                && Set(self.workspace.gitStatus.changes.map { $0.relativePath.trimmingCharacters(in: ["/"]) }) == expected
        }
    }

    private func change(_ path: String) throws -> IDEGitChange {
        try XCTUnwrap(workspace.gitStatus.changes.first { $0.relativePath == path })
    }

    private func discard(_ path: String) async throws {
        var finished = false
        var failure: String?
        workspace.gitStatus.revert(
            path: try change(path).path,
            then: { finished = true },
            onFailure: { failure = $0; finished = true }
        )
        try await waitUntil("discard of \(path)") { finished }
        XCTAssertNil(failure)
    }

    private func stagedPaths() async throws -> [String] {
        try await runner.run(["diff", "--cached", "--name-only"], in: root).text
            .split(separator: "\n").map(String.init)
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }
}
