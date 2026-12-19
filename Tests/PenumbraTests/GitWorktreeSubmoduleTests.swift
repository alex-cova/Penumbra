import XCTest
@testable import GitIntelligence

final class GitWorktreeManagementTests: XCTestCase {
    private var directory: URL!
    private var extras: [URL] = []
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-wt-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
        try "1\n".write(to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await git("add", "a.txt")
        try await git("commit", "-qm", "one")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        for url in extras { try? FileManager.default.removeItem(at: url) }
    }

    @discardableResult
    private func git(_ args: String..., in dir: URL? = nil) async throws -> String {
        try await runner.run(args, in: dir ?? directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func repo() async throws -> GitRepository {
        let found = await GitRepository.discover(from: directory)
        return try XCTUnwrap(found)
    }

    private func sibling(_ name: String) -> URL {
        let url = directory.deletingLastPathComponent().appendingPathComponent("\(name)-\(UUID().uuidString)")
        extras.append(url)
        return url
    }

    func testTheParserReadsLockedAndPrunableLines() {
        let text = """
        worktree /r
        HEAD aaaa
        branch refs/heads/main

        worktree /r-locked
        HEAD bbbb
        branch refs/heads/topic
        locked on a USB drive

        worktree /r-gone
        HEAD cccc
        detached
        prunable gitdir file points to non-existent location
        """
        let trees = GitWorktreeParser.parse(text)
        XCTAssertEqual(trees.count, 3)
        XCTAssertFalse(trees[0].isLocked)
        XCTAssertTrue(trees[1].isLocked)
        XCTAssertEqual(trees[1].lockReason, "on a USB drive")
        XCTAssertTrue(trees[2].isPrunable)
        XCTAssertTrue(trees[2].isDetached)
    }

    func testAWorktreeShowsItsDirtyStateAndCanBeLockedAndUnlocked() async throws {
        let repo = try await repo()
        let path = sibling("wt").path
        _ = try await repo.worktreeAdd(path: path, branch: "topic")
        var trees = try await repo.worktreeList()
        XCTAssertEqual(trees.count, 2)
        var states = await repo.worktreeStates(trees)
        XCTAssertEqual(states[trees[1].path]?.changedCount, 0)

        try "x\n".write(to: URL(fileURLWithPath: path).appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try "2\n".write(to: URL(fileURLWithPath: path).appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        states = await repo.worktreeStates(trees)
        XCTAssertEqual(states[trees[1].path]?.changedCount, 2)
        XCTAssertEqual(states[trees[0].path]?.changedCount, 0, "the main tree is separate")

        try await repo.worktreeLock(path: path, reason: "in use")
        trees = try await repo.worktreeList()
        XCTAssertTrue(trees[1].isLocked)
        XCTAssertEqual(trees[1].lockReason, "in use")
        try await repo.worktreeUnlock(path: path)
        trees = try await repo.worktreeList()
        XCTAssertFalse(trees[1].isLocked)
    }

    func testRemovalIsAssessedBeforeAnythingIsLost() async throws {
        let repo = try await repo()
        let path = sibling("wt").path
        _ = try await repo.worktreeAdd(path: path, branch: "topic")
        let main = await repo.assessWorktreeRemoval(path: directory.path)
        XCTAssertFalse(main.canRemove, "the main working tree")
        XCTAssertTrue(main.blockers.first?.contains("main working tree") == true)

        // A commit and an uncommitted file in the worktree.
        let url = URL(fileURLWithPath: path)
        try "t\n".write(to: url.appendingPathComponent("t.txt"), atomically: true, encoding: .utf8)
        try await git("add", "t.txt", in: url)
        try await git("commit", "-qm", "topic work", in: url)
        try "wip\n".write(to: url.appendingPathComponent("wip.txt"), atomically: true, encoding: .utf8)
        let assessment = await repo.assessWorktreeRemoval(path: path)
        XCTAssertTrue(assessment.canRemove)
        XCTAssertTrue(assessment.needsForce)
        XCTAssertEqual(assessment.changedCount, 1)
        XCTAssertEqual(assessment.unmergedCommits, 1)
        XCTAssertEqual(assessment.warnings.count, 2)

        // Git itself refuses the unforced removal; the branch survives a forced one.
        do { _ = try await repo.worktreeRemove(path: path); XCTFail("dirty removal should be refused") } catch {}
        _ = try await repo.worktreeRemove(path: path, force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let branch = try await git("rev-parse", "--verify", "topic")
        XCTAssertFalse(branch.isEmpty, "removing the worktree keeps its branch")
    }

    func testALockedWorktreeCannotBeRemovedAndAStaleOneCanBePruned() async throws {
        let repo = try await repo()
        let locked = sibling("locked").path
        _ = try await repo.worktreeAdd(path: locked, branch: "locked-branch")
        try await repo.worktreeLock(path: locked, reason: "keep")
        let assessment = await repo.assessWorktreeRemoval(path: locked)
        XCTAssertFalse(assessment.canRemove)
        XCTAssertTrue(assessment.blockers.first?.contains("locked (keep)") == true, "\(assessment.blockers)")
        try await repo.worktreeUnlock(path: locked)

        let stale = sibling("stale").path
        _ = try await repo.worktreeAdd(path: stale, branch: "stale-branch")
        try FileManager.default.removeItem(atPath: stale)
        let before = try await repo.worktreeList()
        XCTAssertTrue(before.contains { $0.isPrunable })
        let states = await repo.worktreeStates(before)
        XCTAssertNil(states[before.first { $0.isPrunable }!.path], "a missing folder has no state")
        try await repo.worktreePrune()
        let after = try await repo.worktreeList()
        XCTAssertFalse(after.contains { $0.isPrunable })
    }

    func testAnUnknownPathIsNotAWorktree() async throws {
        let repo = try await repo()
        let assessment = await repo.assessWorktreeRemoval(path: "/nowhere/at/all")
        XCTAssertFalse(assessment.canRemove)
        do { try await repo.worktreeLock(path: "--force"); XCTFail("refused") } catch {}
    }
}

final class GitSubmoduleTests: XCTestCase {
    private var root: URL!
    private var parent: URL!
    private var child: URL!
    private let runner = SystemGitRunner()

    /// A local path is a `file` transport, which git refuses for submodules unless told otherwise.
    private static let allowFile = [("GIT_CONFIG_COUNT", "1"), ("GIT_CONFIG_KEY_0", "protocol.file.allow"), ("GIT_CONFIG_VALUE_0", "always")]

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        for (key, value) in Self.allowFile { setenv(key, value, 1) }
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-sub-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        parent = root.appendingPathComponent("parent")
        child = root.appendingPathComponent("child")
        for dir in [parent!, child!] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                         ["config", "commit.gpgsign", "false"], ["config", "protocol.file.allow", "always"]] {
                _ = try await runner.run(args, in: dir)
            }
        }
        try "c1\n".write(to: child.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "c.txt"], in: child)
        _ = try await runner.run(["commit", "-qm", "child one"], in: child)
        try "p\n".write(to: parent.appendingPathComponent("p.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "p.txt"], in: parent)
        _ = try await runner.run(["commit", "-qm", "parent one"], in: parent)
        _ = try await runner.run(["submodule", "add", "-q", child.path, "libs/child"], in: parent)
        _ = try await runner.run(["commit", "-qm", "add submodule"], in: parent)
    }

    override func tearDown() async throws {
        for (key, _) in Self.allowFile { unsetenv(key) }
        try? FileManager.default.removeItem(at: root)
    }

    private func repo() async throws -> GitRepository {
        let found = await GitRepository.discover(from: parent)
        return try XCTUnwrap(found)
    }

    func testTheStatusParserReadsEveryState() {
        let text = """
         1111111111111111111111111111111111111111 ok/path (heads/main)
        -2222222222222222222222222222222222222222 not/cloned
        +3333333333333333333333333333333333333333 moved/path (v1.0-2-gabcdef)
        U4444444444444444444444444444444444444444 conflicted/path
         5555555555555555555555555555555555555555 a path/with spaces (heads/x)
        """
        let parsed = GitSubmoduleParser.parseStatus(text)
        XCTAssertEqual(parsed.map(\.state), [.upToDate, .uninitialized, .modified, .conflicted, .upToDate])
        XCTAssertEqual(parsed[0].describe, "heads/main")
        XCTAssertNil(parsed[1].describe)
        XCTAssertEqual(parsed[4].path, "a path/with spaces")
    }

    func testTheModulesParserPairsNamesPathsAndUrls() {
        let data = "submodule.libs/a.b.path\nlibs/a.b\0submodule.libs/a.b.url\nhttps://x/y.git\0submodule.z.path\nz\0"
        let parsed = GitSubmoduleParser.parseModules(data)
        XCTAssertEqual(parsed.map(\.path), ["libs/a.b", "z"])
        XCTAssertEqual(parsed[0].name, "libs/a.b")
        XCTAssertEqual(parsed[0].url, "https://x/y.git")
        XCTAssertNil(parsed[1].url)
    }

    func testARepositoryWithoutSubmodulesListsNone() async throws {
        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        _ = try await runner.run(["init", "-q"], in: plain)
        let found = await GitRepository.discover(from: plain)
        let list = try await XCTUnwrap(found).submodules()
        XCTAssertTrue(list.isEmpty)
    }

    func testASubmoduleIsListedAndFollowsInitUpdateAndSync() async throws {
        let repo = try await repo()
        var modules = try await repo.submodules()
        XCTAssertEqual(modules.count, 1)
        XCTAssertEqual(modules[0].path, "libs/child")
        XCTAssertEqual(modules[0].url, child.path)
        XCTAssertEqual(modules[0].state, .upToDate)

        // The child moves on; the parent records the old commit, so a checkout of the new one is "modified".
        try "c2\n".write(to: child.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["commit", "-qam", "child two"], in: child)
        let inside = parent.appendingPathComponent("libs/child")
        _ = try await runner.run(["pull", "-q", "origin", "main"], in: inside)
        modules = try await repo.submodules()
        XCTAssertEqual(modules[0].state, .modified)

        // Update checks the recorded commit out again.
        try await repo.submoduleUpdate(paths: ["libs/child"], initialize: false, recursive: false)
        modules = try await repo.submodules()
        XCTAssertEqual(modules[0].state, .upToDate)

        // Remove the checkout's registration: it is uninitialized until init + update.
        _ = try await runner.run(["submodule", "deinit", "-f", "libs/child"], in: parent)
        modules = try await repo.submodules()
        XCTAssertEqual(modules[0].state, .uninitialized)
        try await repo.submoduleInit(paths: ["libs/child"])
        try await repo.submoduleUpdate(paths: ["libs/child"])
        modules = try await repo.submodules()
        XCTAssertEqual(modules[0].state, .upToDate)

        try await repo.submoduleSync()
    }

    func testAnOptionLookingSubmodulePathIsRefused() async throws {
        let repo = try await repo()
        do { try await repo.submoduleInit(paths: ["--all"]); XCTFail("refused") } catch {}
        do { try await repo.submoduleUpdate(paths: ["-f"]); XCTFail("refused") } catch {}
    }
}
