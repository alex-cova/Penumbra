import GitIntelligence
import XCTest
@testable import Umbra

final class IDEGitWorktreeNamingTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/work/app", isDirectory: true)

    func testTheDefaultFolderSitsBesideTheRepositoryAndFlattensSlashes() {
        XCTAssertEqual(IDEGitWorktreeNaming.defaultFolder(repositoryRoot: root, branch: "feature/login ui").path, "/work/app-feature-login-ui")
        XCTAssertEqual(IDEGitWorktreeNaming.defaultFolder(repositoryRoot: root, branch: "").path, "/work/app-worktree")
    }

    func testProblemsAreNamedBeforeAnythingRuns() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("wtn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let repo = parent.appendingPathComponent("app")
        let fresh = parent.appendingPathComponent("app-topic")
        XCTAssertNil(IDEGitWorktreeNaming.problem(branch: "topic", folder: fresh, repositoryRoot: repo))
        XCTAssertEqual(IDEGitWorktreeNaming.problem(branch: " ", folder: fresh, repositoryRoot: repo), "Enter a branch name.")
        XCTAssertNotNil(IDEGitWorktreeNaming.problem(branch: "-x", folder: fresh, repositoryRoot: repo))
        XCTAssertNotNil(IDEGitWorktreeNaming.problem(branch: "t", folder: repo.appendingPathComponent("inside"), repositoryRoot: repo), "inside the repository")
        XCTAssertNotNil(IDEGitWorktreeNaming.problem(branch: "t", folder: repo, repositoryRoot: repo))
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        XCTAssertTrue(IDEGitWorktreeNaming.problem(branch: "t", folder: fresh, repositoryRoot: repo)?.contains("already exists") == true)
        XCTAssertNotNil(IDEGitWorktreeNaming.problem(branch: "t", folder: parent.appendingPathComponent("no/such/leaf"), repositoryRoot: repo), "missing parent")
    }

    func testAgentOwnershipComparesStandardizedPaths() {
        let records = [IDEAgentWorktreeRecord(path: "/a/b/../wt", branch: "agent/x", createdAt: Date())]
        XCTAssertTrue(IDEGitWorktreeNaming.isAgentOwned(path: "/a/wt", records: records))
        XCTAssertFalse(IDEGitWorktreeNaming.isAgentOwned(path: "/a/other", records: records))
    }

    func testRowBadgesAndStateWords() {
        let plain = GitWorktree(path: "/p", head: "abc", branch: "x", isBare: false, isDetached: false)
        XCTAssertEqual(IDEGitWorktreePresentation.badges(tree: plain, isMain: false, isCurrent: false, isAgentOwned: false), [])
        let locked = GitWorktree(path: "/p", head: "abc", branch: "x", isBare: false, isDetached: false, isLocked: true, lockReason: "usb", isPrunable: false)
        XCTAssertEqual(
            IDEGitWorktreePresentation.badges(tree: locked, isMain: true, isCurrent: true, isAgentOwned: true),
            ["this window", "main", "locked: usb", "agent"])
        XCTAssertEqual(IDEGitWorktreePresentation.stateText(state: GitWorktreeState(changedCount: 0), tree: plain), "Clean")
        XCTAssertEqual(IDEGitWorktreePresentation.stateText(state: GitWorktreeState(changedCount: 1), tree: plain), "1 changed file")
        XCTAssertEqual(IDEGitWorktreePresentation.stateText(state: GitWorktreeState(changedCount: 3), tree: plain), "3 changed files")
        XCTAssertEqual(IDEGitWorktreePresentation.stateText(state: nil, tree: plain), "Reading…")
        let gone = GitWorktree(path: "/p", head: "abc", branch: nil, isBare: false, isDetached: true, isLocked: false, lockReason: nil, isPrunable: true)
        XCTAssertTrue(IDEGitWorktreePresentation.stateText(state: nil, tree: gone).contains("gone"))
    }
}

final class IDEGitRepositoryDirectoryTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    func testARepositoryAppearsOnceInTheFirstGroupThatHasIt() {
        let sections = IDEGitRepositoryDirectory.sections(
            openRoots: [url("/r/a"), url("/r/b")],
            favorites: [url("/r/b"), url("/r/c")],
            recents: [url("/r/a"), url("/r/c"), url("/r/d")],
            current: url("/r/a"), exists: { _ in true })
        XCTAssertEqual(sections.open.map(\.name), ["a", "b"])
        XCTAssertEqual(sections.favorites.map(\.name), ["c"])
        XCTAssertEqual(sections.recents.map(\.name), ["d"])
        XCTAssertTrue(sections.open[0].isCurrent)
        XCTAssertTrue(sections.open[1].isFavorite, "an open window can also be a favorite")
    }

    func testMissingFoldersAreDroppedExceptForOpenWindows() {
        let sections = IDEGitRepositoryDirectory.sections(
            openRoots: [url("/gone/open")], favorites: [url("/gone/fav")], recents: [url("/gone/recent")],
            current: nil, exists: { _ in false })
        XCTAssertEqual(sections.open.count, 1)
        XCTAssertTrue(sections.favorites.isEmpty)
        XCTAssertTrue(sections.recents.isEmpty)
    }

    func testRecentsAreLimited() {
        let many = (0..<30).map { url("/r/p\($0)") }
        let sections = IDEGitRepositoryDirectory.sections(openRoots: [], favorites: [], recents: many, current: nil, exists: { _ in true })
        XCTAssertEqual(sections.recents.count, IDEGitRepositoryDirectory.recentLimit)
        XCTAssertEqual(sections.recents.first?.name, "p0")
    }

    func testFavoritesToggleAndKeepTheirOrder() {
        let suite = UserDefaults(suiteName: "fav-\(UUID().uuidString)")!
        XCTAssertTrue(IDEGitFavoriteRepositories.toggle(url("/r/one"), defaults: suite))
        XCTAssertTrue(IDEGitFavoriteRepositories.toggle(url("/r/two"), defaults: suite))
        XCTAssertEqual(IDEGitFavoriteRepositories.all(defaults: suite).map(\.path), ["/r/one", "/r/two"])
        XCTAssertTrue(IDEGitFavoriteRepositories.contains(url("/r/one/"), defaults: suite), "a trailing slash is the same folder")
        XCTAssertFalse(IDEGitFavoriteRepositories.toggle(url("/r/one"), defaults: suite))
        XCTAssertEqual(IDEGitFavoriteRepositories.all(defaults: suite).map(\.path), ["/r/two"])
    }
}

final class IDEGitSubmodulePresentationTests: XCTestCase {
    private func module(_ state: GitSubmoduleState, describe: String? = nil) -> GitSubmodule {
        GitSubmodule(path: "libs/x", name: "libs/x", url: "u", hash: "abc", state: state, describe: describe)
    }

    func testEachStateHasWordsAndTheRightAction() {
        XCTAssertEqual(IDEGitSubmodulePresentation.actionTitle(module(.uninitialized)), "Initialize and Update")
        XCTAssertEqual(IDEGitSubmodulePresentation.actionTitle(module(.modified)), "Update")
        XCTAssertNil(IDEGitSubmodulePresentation.actionTitle(module(.upToDate)))
        XCTAssertNil(IDEGitSubmodulePresentation.actionTitle(module(.conflicted)), "a conflict is resolved in the merge, not updated over")
        XCTAssertEqual(IDEGitSubmodulePresentation.stateText(module(.upToDate, describe: "heads/main")), "At the recorded commit (heads/main)")
        XCTAssertEqual(IDEGitSubmodulePresentation.stateText(module(.uninitialized)), "Not cloned")
    }

    func testTheSummaryCountsWhatNeedsAnUpdate() {
        XCTAssertEqual(IDEGitSubmodulePresentation.summary([]), "No submodules")
        XCTAssertEqual(IDEGitSubmodulePresentation.summary([module(.upToDate)]), "1 submodule, all at the recorded commit")
        XCTAssertEqual(IDEGitSubmodulePresentation.summary([module(.upToDate), module(.modified), module(.uninitialized)]), "2 of 3 need an update")
    }
}

final class IDEGitStashSidebarTests: XCTestCase {
    func testStashesGetASectionAfterTagsAndKeepTheirOrder() {
        let stashes = [
            GitStash(hash: "h1", index: 0, date: Date(), subject: "On main: newest"),
            GitStash(hash: "h2", index: 1, date: Date(), subject: "WIP on main: 1a2b3c4 older"),
        ]
        let tree = IDEGitRefTree.build(branches: [], tags: [GitTag(name: "v1", commit: "c", isAnnotated: false, subject: "", date: Date())], remotes: [], stashes: stashes)
        XCTAssertEqual(tree.map(\.id), [IDEGitRefTree.tagsID, IDEGitRefTree.stashesID])
        let section = try! XCTUnwrap(tree.last)
        XCTAssertEqual(section.children.map(\.kind), [.stash, .stash])
        XCTAssertEqual(section.children.map(\.tip), ["h1", "h2"])
        XCTAssertEqual(section.children.first?.refName, "stash@{0}")
        XCTAssertEqual(section.refCount, 2)
    }

    func testNoStashesNoSection() {
        XCTAssertTrue(IDEGitRefTree.build(branches: [], tags: [], remotes: []).isEmpty)
    }
}

@MainActor
final class IDEGitWorktreeModelTests: XCTestCase {
    private var directory: URL!
    private var extras: [URL] = []
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        IDEWorkspace.isSessionPersistenceEnabled = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-wtm-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
        try "1\n".write(to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "a.txt"], in: directory)
        _ = try await runner.run(["commit", "-q", "-m", "one"], in: directory)
    }

    override func tearDown() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = true
        try? FileManager.default.removeItem(at: directory)
        for url in extras { try? FileManager.default.removeItem(at: url) }
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private func loadedModel() async throws -> IDEGitStatusModel {
        let model = IDEGitStatusModel()
        model.setRoot(directory)
        try await waitUntil("the status") { model.workspaceSnapshot != nil && model.currentBranch == "main" }
        return model
    }

    private func list() async throws -> [GitWorktree] {
        let found = await GitRepository.discover(from: directory)
        return try await XCTUnwrap(found).worktreeList()
    }

    func testAddingAWorktreeCreatesItsBranchAndTellsTheWorkspace() async throws {
        let model = try await loadedModel()
        var changed = 0
        model.onWorktreesChanged = { changed += 1 }
        let folder = directory.deletingLastPathComponent().appendingPathComponent("wtm-new-\(UUID().uuidString)")
        extras.append(folder)
        model.addWorktree(branch: "topic", startPoint: "main", folder: folder, open: false)
        try await waitUntil("the worktree") { changed > 0 }
        let trees = try await list()
        XCTAssertEqual(trees.count, 2)
        XCTAssertEqual(trees.last?.branch, "topic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.txt").path))
    }

    func testTheWorktreeThisWindowIsOnAndAnAgentsWorktreeAreRefused() async throws {
        let model = try await loadedModel()
        let folder = directory.deletingLastPathComponent().appendingPathComponent("wtm-keep-\(UUID().uuidString)")
        extras.append(folder)
        _ = try await runner.run(["worktree", "add", "-q", "-b", "keep", folder.path], in: directory)
        let tree = try await list().last!

        model.requestRemoveWorktree(tree, isCurrentWindow: true, isAgentOwned: false)
        XCTAssertTrue(model.actionFailed)
        XCTAssertTrue(model.actionStatus.contains("This window is on that worktree"))

        model.requestRemoveWorktree(tree, isCurrentWindow: false, isAgentOwned: true)
        XCTAssertTrue(model.actionStatus.contains("agent panel"))
        XCTAssertNil(model.sheets.current, "no confirmation is offered for an agent's worktree")
        let still = try await list()
        XCTAssertEqual(still.count, 2, "nothing was removed")
    }

    func testRemovalAsksFirstAndDiscardsOnlyWhatTheSheetNamed() async throws {
        let model = try await loadedModel()
        let folder = directory.deletingLastPathComponent().appendingPathComponent("wtm-rm-\(UUID().uuidString)")
        extras.append(folder)
        _ = try await runner.run(["worktree", "add", "-q", "-b", "rm", folder.path], in: directory)
        try "wip\n".write(to: folder.appendingPathComponent("wip.txt"), atomically: true, encoding: .utf8)
        let tree = try await list().last!

        var changed = 0
        model.onWorktreesChanged = { changed += 1 }
        model.requestRemoveWorktree(tree, isCurrentWindow: false, isAgentOwned: false)
        try await waitUntil("the confirmation") { model.sheets.current != nil }
        guard case .confirm(let confirmation)? = model.sheets.current else { return XCTFail("expected a confirmation") }
        XCTAssertTrue(confirmation.isDestructive, "uncommitted files make it destructive")
        XCTAssertTrue(confirmation.message.contains("1 uncommitted file"))
        XCTAssertTrue(confirmation.message.contains("The branch stays"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "nothing is removed until the user confirms")

        confirmation.action()
        try await waitUntil("the removal") { changed > 0 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let branches = try await runner.run(["branch", "--list", "rm"], in: directory).text
        XCTAssertTrue(branches.contains("rm"), "the branch survives")
    }

    func testALockedWorktreeIsRefusedWithItsReason() async throws {
        let model = try await loadedModel()
        let folder = directory.deletingLastPathComponent().appendingPathComponent("wtm-lock-\(UUID().uuidString)")
        extras.append(folder)
        _ = try await runner.run(["worktree", "add", "-q", "-b", "lk", folder.path], in: directory)
        _ = try await runner.run(["worktree", "lock", "--reason", "on a stick", folder.path], in: directory)
        let tree = try await list().last!
        XCTAssertTrue(tree.isLocked)
        model.requestRemoveWorktree(tree, isCurrentWindow: false, isAgentOwned: false)
        try await waitUntil("the refusal") { model.actionFailed }
        XCTAssertTrue(model.actionStatus.contains("on a stick"))
        XCTAssertNil(model.sheets.current)
    }

    func testSelectingAStashSelectsItsFirstFileForTheInspector() async throws {
        try "2\n".write(to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["stash", "push", "-q", "-m", "wip"], in: directory)
        let model = try await loadedModel()
        model.loadStashes()
        try await waitUntil("the stash list") { !model.stashes.isEmpty }
        let stash = try XCTUnwrap(model.stashes.first)
        model.selectStash(stash.hash)
        XCTAssertNil(model.selectedStashFileID, "cleared while the files load")
        try await waitUntil("the first file") { model.selectedStashFileID != nil }
        XCTAssertEqual(model.stashFiles.first?.id, model.selectedStashFileID)
        // Choosing another stash starts over.
        model.selectStash(nil)
        XCTAssertNil(model.selectedStashFileID)
    }

    func testSubmodulesLoadIntoTheModel() async throws {
        let model = try await loadedModel()
        model.loadSubmodules()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(model.submodules.isEmpty, "a repository without .gitmodules lists none")
    }
}

@MainActor
final class IDEGitCommitGraphModelTests: XCTestCase {
    private var directory: URL!
    private let runner = SystemGitRunner()
    private let key = IDEGitPreferences.writesCommitGraphKey
    private var savedPreference: Any?

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        IDEWorkspace.isSessionPersistenceEnabled = false
        savedPreference = UserDefaults.standard.object(forKey: key)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-cgm-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"], ["config", "gc.auto", "0"]] {
            _ = try await runner.run(args, in: directory)
        }
        for i in 1...3 { _ = try await runner.run(["commit", "-q", "--allow-empty", "-m", "c\(i)"], in: directory) }
    }

    override func tearDown() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = true
        if let savedPreference { UserDefaults.standard.set(savedPreference, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    func testItIsOnByDefaultAndASmallRepositoryIsLeftAlone() async throws {
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(IDEGitPreferences.writesCommitGraph)
        let model = IDEGitStatusModel()
        model.setRoot(directory)
        try await waitUntil("the check") { model.lastCommitGraphOutcome != nil }
        XCTAssertEqual(model.lastCommitGraphOutcome, .tooSmall(commits: 3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git/objects/info/commit-graph").path))
    }

    func testTurnedOffItNeverLooks() async throws {
        IDEGitPreferences.writesCommitGraph = false
        let model = IDEGitStatusModel()
        model.setRoot(directory)
        try await waitUntil("the history") { model.historyDidLoad }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(model.lastCommitGraphOutcome)
        XCTAssertNil(model.commitGraphCheckedRoot)
    }
}
