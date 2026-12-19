import GitIntelligence
import XCTest
@testable import Umbra

final class IDEGitToolbarRulesTests: XCTestCase {
    private func branch(upstream: String?, ahead: Int = 0, gone: Bool = false) -> GitBranch {
        GitBranch(name: "main", kind: .local, hash: "h", isCurrent: true, upstream: upstream, ahead: ahead, behind: 0, upstreamIsGone: gone)
    }

    func testUndoIsOfferedOnlyForACommitThatHasNotLeftThisMac() {
        XCTAssertFalse(IDEGitToolbarRules.canUndoCommit(currentBranch: nil, sync: nil, hasHead: true))
        XCTAssertFalse(IDEGitToolbarRules.canUndoCommit(currentBranch: branch(upstream: nil), sync: nil, hasHead: false), "nothing to undo before the first commit")
        XCTAssertTrue(IDEGitToolbarRules.canUndoCommit(currentBranch: branch(upstream: nil), sync: nil, hasHead: true), "no upstream: never pushed")
        XCTAssertTrue(IDEGitToolbarRules.canUndoCommit(currentBranch: branch(upstream: "origin/main", gone: true), sync: nil, hasHead: true))
        XCTAssertFalse(IDEGitToolbarRules.canUndoCommit(currentBranch: branch(upstream: "origin/main", ahead: 0), sync: nil, hasHead: true), "in sync: the commit is published")
        XCTAssertTrue(IDEGitToolbarRules.canUndoCommit(currentBranch: branch(upstream: "origin/main", ahead: 2), sync: nil, hasHead: true))
        let sync = GitSyncStatus(upstream: "origin/main", ahead: 0, behind: 3, outgoing: [], incoming: [])
        XCTAssertFalse(IDEGitToolbarRules.canUndoCommit(currentBranch: branch(upstream: "origin/main", ahead: 5), sync: sync, hasHead: true), "the sync status wins over the branch's count")
    }

    func testSyncText() {
        XCTAssertNil(IDEGitToolbarRules.syncText(ahead: 0, behind: 0))
        XCTAssertEqual(IDEGitToolbarRules.syncText(ahead: 2, behind: 0), "↑2")
        XCTAssertEqual(IDEGitToolbarRules.syncText(ahead: 0, behind: 1), "↓1")
        XCTAssertEqual(IDEGitToolbarRules.syncText(ahead: 2, behind: 1), "↑2 ↓1")
    }

    func testStatusBarText() {
        XCTAssertEqual(IDEGitStatusBarText.commits(loaded: 300, total: 12_345, isFiltered: false, isComplete: false), "300 of 12,345 commits")
        XCTAssertEqual(IDEGitStatusBarText.commits(loaded: 40, total: 40, isFiltered: false, isComplete: true), "40 commits")
        XCTAssertEqual(IDEGitStatusBarText.commits(loaded: 1, total: nil, isFiltered: false, isComplete: true), "1 commit")
        XCTAssertEqual(IDEGitStatusBarText.commits(loaded: 0, total: nil, isFiltered: true, isComplete: true), "0 matches")
        XCTAssertEqual(IDEGitStatusBarText.commits(loaded: 1, total: 99, isFiltered: true, isComplete: true), "1 match")
        XCTAssertEqual(IDEGitStatusBarText.sync(ahead: 0, behind: 0, hasUpstream: true), "Up to date")
        XCTAssertEqual(IDEGitStatusBarText.sync(ahead: 1, behind: 2, hasUpstream: true), "↑1 ↓2")
        XCTAssertEqual(IDEGitStatusBarText.sync(ahead: 0, behind: 0, hasUpstream: false), "No upstream")
    }
}

/// The inspector's loading, over a real repository.
@MainActor
final class IDEGitInspectorModelTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-inspector-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runner = SystemGitRunner()
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
        try await IDEGitHistoryStoreTests.buildHistory(40, in: directory)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func makeModel() -> IDEGitInspectorModel {
        let model = IDEGitInspectorModel()
        let root = directory!
        model.repository = { await GitRepository.discover(from: root) }
        model.branchesProvider = { _ in ["main"] }
        return model
    }

    private func hashes() async throws -> [String] {
        let discovered = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(discovered)
        return try await repo.log(scope: .all, limit: 40).map(\.hash)
    }

    private func wait(_ model: IDEGitInspectorModel, _ condition: (IDEGitInspectorModel.Content) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition(model.content) {
            if Date() > deadline { return XCTFail("timed out; content is \(model.content)") }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
    }

    func testACommitLoadsItsMessageFilesAndBranches() async throws {
        let all = try await hashes()
        let model = makeModel()
        model.showCommit(all[3])
        XCTAssertEqual(model.content, .loading)
        try await wait(model) { if case .commit = $0 { true } else { false } }
        guard case .commit(let details) = model.content else { return XCTFail() }
        XCTAssertEqual(details.commit.hash, all[3])
        XCTAssertEqual(details.commit.subject, "commit 37")
        XCTAssertEqual(details.body, "", "the subject is not repeated as the body")
        XCTAssertEqual(details.files.map(\.file.path), ["f.txt"])
        XCTAssertEqual(details.files.first?.additions, 1)
        XCTAssertEqual(details.files.first?.deletions, 1)
        XCTAssertEqual(details.branches, ["main"])
    }

    func testTheBodyIsTheMessageWithoutItsSubject() {
        XCTAssertEqual(IDEGitInspectorModel.messageBody(afterSubjectIn: "Fix it"), "")
        XCTAssertEqual(IDEGitInspectorModel.messageBody(afterSubjectIn: "Fix it\n"), "")
        XCTAssertEqual(IDEGitInspectorModel.messageBody(afterSubjectIn: "Fix it\n\nMore detail\nand more\n"), "More detail\nand more")
    }

    func testTheRootCommitHasNoParentAndAddsItsFile() async throws {
        let all = try await hashes()
        let model = makeModel()
        model.showCommit(all[39])
        try await wait(model) { if case .commit = $0 { true } else { false } }
        guard case .commit(let details) = model.content else { return XCTFail() }
        XCTAssertTrue(details.commit.parents.isEmpty)
        XCTAssertEqual(details.files.first?.file.status, "A")
    }

    func testASecondVisitIsServedFromTheCache() async throws {
        let all = try await hashes()
        let model = makeModel()
        model.showCommit(all[0])
        try await wait(model) { if case .commit = $0 { true } else { false } }
        model.showCommit(all[1])
        try await wait(model) { if case .commit(let d) = $0 { d.commit.hash == all[1] } else { false } }
        let loads = model.loadCount

        model.showCommit(all[0])
        if case .commit(let details) = model.content { XCTAssertEqual(details.commit.hash, all[0]) } else { XCTFail("no wait needed for a cached commit") }
        XCTAssertEqual(model.loadCount, loads, "no git process for a commit seen before")
        model.invalidate()
        XCTAssertEqual(model.cachedCount, 0)
    }

    func testTheCacheIsBounded() async throws {
        let all = try await hashes()
        let model = makeModel()
        for hash in all.prefix(IDEGitInspectorModel.cacheLimit + 4) {
            model.showCommit(hash)
            try await wait(model) { if case .commit(let d) = $0 { d.commit.hash == hash } else { false } }
        }
        XCTAssertEqual(model.cachedCount, IDEGitInspectorModel.cacheLimit)
    }

    func testTheLastSelectionWinsWhenTheSelectionMovesFast() async throws {
        let all = try await hashes()
        let model = makeModel()
        model.showCommit(all[5])
        model.showCommit(all[6])
        try await wait(model) { if case .commit = $0 { true } else { false } }
        try await Task.sleep(nanoseconds: 300_000_000)
        guard case .commit(let details) = model.content else { return XCTFail() }
        XCTAssertEqual(details.commit.hash, all[6], "the commit that was passed over never replaces the one shown")
    }

    func testTwoCommitsAreComparedOlderToNewer() async throws {
        let all = try await hashes()
        let model = makeModel()
        model.showComparison(older: all[10], newer: all[2])
        try await wait(model) { if case .comparison = $0 { true } else { false } }
        guard case .comparison(let comparison) = model.content else { return XCTFail() }
        XCTAssertEqual(comparison.older?.hash, all[10])
        XCTAssertEqual(comparison.newer?.hash, all[2])
        XCTAssertEqual(comparison.files.map(\.path), ["f.txt"])
        XCTAssertEqual(comparison.commitsOnlyInNewer, 8)
    }

    func testAnUnknownCommitFailsWithAMessage() async throws {
        let model = makeModel()
        model.showCommit(String(repeating: "a", count: 40))
        try await wait(model) { if case .failed = $0 { true } else { false } }
    }

    func testClearingTheSelectionShowsNothingAndDropsAFileChoice() async throws {
        let all = try await hashes()
        let model = makeModel()
        model.showCommit(all[0])
        try await wait(model) { if case .commit = $0 { true } else { false } }
        model.selectedFile = "f.txt"
        model.showNothing()
        XCTAssertEqual(model.content, .empty)
        XCTAssertNil(model.selectedFile)
    }
}
