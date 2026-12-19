import XCTest
@testable import GitIntelligence

/// Merge, rebase, cherry-pick and branch-move previews, and the compare-and-set branch move, against real git.
final class GitOperationPreviewTests: XCTestCase {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-preview-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    @discardableResult
    fileprivate func git(_ args: [String]) async throws -> String {
        try await runner.run(args, in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate func commit(_ file: String, _ text: String, _ message: String) async throws {
        try text.write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await git(["add", file])
        try await git(["commit", "-qm", message])
    }

    fileprivate func repo() async throws -> GitRepository {
        let found = await GitRepository.discover(from: directory)
        return try XCTUnwrap(found)
    }

    /// main: base ── m1 (edits a.txt); feature: base ── f1 (edits a.txt differently) ── f2 (adds b.txt);
    /// clean: base ── c1 (adds c.txt). HEAD is main.
    private func buildBranches() async throws {
        try await commit("a.txt", "one\ntwo\nthree\n", "base")
        try await git(["checkout", "-qb", "feature"])
        try await commit("a.txt", "one\nFEATURE\nthree\n", "f1")
        try await commit("b.txt", "b\n", "f2")
        try await git(["checkout", "-q", "main"])
        try await git(["checkout", "-qb", "clean"])
        try await commit("c.txt", "c\n", "c1")
        try await git(["checkout", "-q", "main"])
        try await commit("a.txt", "one\nMAIN\nthree\n", "m1")
    }

    func testMergingBranchesThatTouchTheSameLinePredictsTheConflict() async throws {
        try await buildBranches()
        let preview = try await repo().previewMerge(source: "feature", into: "main")
        XCTAssertEqual(preview.kind, .merge)
        XCTAssertEqual(preview.commitCount, 2)
        XCTAssertEqual(preview.commits.map(\.subject), ["f2", "f1"])
        XCTAssertFalse(preview.isFastForward)
        XCTAssertFalse(preview.isUpToDate)
        XCTAssertEqual(preview.conflictedFiles, ["a.txt"])
        // Nothing was changed by looking.
        let head = try await git(["rev-parse", "main"])
        XCTAssertEqual(head, preview.destinationHash)
        let status = try await git(["status", "--porcelain"])
        XCTAssertEqual(status, "")
    }

    func testAMergeThatIsCleanFastForwardsOrIsUpToDate() async throws {
        try await buildBranches()
        let repo = try await repo()
        let clean = try await repo.previewMerge(source: "clean", into: "main")
        XCTAssertEqual(clean.conflictedFiles, [])
        XCTAssertFalse(clean.isFastForward)

        try await git(["branch", "ahead", "main"])
        try await git(["checkout", "-q", "ahead"])
        try await commit("d.txt", "d\n", "ahead1")
        try await git(["checkout", "-q", "main"])
        let forward = try await repo.previewMerge(source: "ahead", into: "main")
        XCTAssertTrue(forward.isFastForward)
        XCTAssertEqual(forward.conflictedFiles, [])

        let already = try await repo.previewMerge(source: "main", into: "ahead")
        XCTAssertTrue(already.isUpToDate)
    }

    func testARebasePreviewListsTheReplayedCommitsAndWarnsAboutPublishedOnes() async throws {
        try await buildBranches()
        let first = try await git(["rev-parse", "feature~1"])
        try await git(["update-ref", "refs/remotes/origin/feature", first])
        let preview = try await repo().previewRebase("feature", onto: "main")
        XCTAssertEqual(preview.commits.map(\.subject), ["f2", "f1"])
        XCTAssertTrue(preview.conflictsAreApproximate)
        XCTAssertEqual(preview.conflictedFiles, ["a.txt"])
        XCTAssertEqual(preview.publishedOn, ["origin/feature"], "f1 is already on the remote, so a rebase rewrites published history")
    }

    func testCherryPickPredictsItsOwnConflictsOnly() async throws {
        try await buildBranches()
        let repo = try await repo()
        let f1 = try await git(["rev-parse", "feature~1"])
        let conflicting = try await repo.previewCherryPick(f1, onto: "main")
        XCTAssertEqual(conflicting.conflictedFiles, ["a.txt"])
        XCTAssertEqual(conflicting.commits.map(\.subject), ["f1"])

        let f2 = try await git(["rev-parse", "feature"])
        let onBase = try await repo.previewCherryPick(f2, onto: "main")
        XCTAssertEqual(onBase.conflictedFiles, [], "f2 only adds b.txt, wherever it goes")

        let m1 = try await git(["rev-parse", "main"])
        let already = try await repo.previewCherryPick(m1, onto: "main")
        XCTAssertTrue(already.isUpToDate)
    }

    func testAMergeCommitCannotBeCherryPicked() async throws {
        try await buildBranches()
        try await git(["merge", "-q", "--no-ff", "-m", "merge clean", "clean"])
        let merge = try await git(["rev-parse", "HEAD"])
        do {
            _ = try await repo().previewCherryPick(merge, onto: "feature")
            XCTFail("a merge commit has two parents")
        } catch {
            XCTAssertTrue("\(error)".contains("merge commit"), "\(error)")
        }
    }

    func testMovingABranchForwardAndBackward() async throws {
        try await buildBranches()
        let repo = try await repo()
        let m1 = try await git(["rev-parse", "main"])
        let base = try await git(["rev-parse", "main~1"])

        // `clean` is one commit past base: moving it to main replaces c1 with m1, so it leaves c1 behind.
        let sideways = try await repo.previewMoveBranch("clean", to: m1)
        XCTAssertFalse(sideways.isFastForward)
        XCTAssertEqual(sideways.droppedCommits.map(\.subject), ["c1"])
        XCTAssertEqual(sideways.commits.map(\.subject), ["m1"])

        // `feature` back to base drops f2 and f1.
        let rewind = try await repo.previewMoveBranch("feature", to: base)
        XCTAssertEqual(rewind.droppedCount, 2)
        XCTAssertEqual(rewind.commitCount, 0)

        try await git(["branch", "behind", base])
        let forward = try await repo.previewMoveBranch("behind", to: m1)
        XCTAssertTrue(forward.isFastForward)
        XCTAssertEqual(forward.droppedCount, 0)
        let same = try await repo.previewMoveBranch("behind", to: base)
        XCTAssertTrue(same.isUpToDate)
    }

    func testMovingTheCheckedOutBranchIsRefusedAndMovingAnotherUsesCompareAndSet() async throws {
        try await buildBranches()
        let repo = try await repo()
        let base = try await git(["rev-parse", "main~1"])
        let f2 = try await git(["rev-parse", "feature"])

        let mainPreview = try await repo.previewMoveBranch("main", to: base)
        XCTAssertTrue(mainPreview.notes.contains { $0.contains("checked out") })
        do {
            try await repo.moveBranch("main", to: base, expecting: mainPreview.sourceHash)
            XCTFail("the checked-out branch must not move")
        } catch {
            XCTAssertTrue("\(error)".contains("checked out"), "\(error)")
        }

        // A stale expectation: another process moved `feature` after the preview.
        let preview = try await repo.previewMoveBranch("feature", to: base)
        try await git(["update-ref", "refs/heads/feature", base])
        do {
            try await repo.moveBranch("feature", to: base, expecting: preview.sourceHash)
            XCTFail("the branch moved since the preview")
        } catch {
            XCTAssertTrue("\(error)".contains("moved since"), "\(error)")
        }

        // With the right expectation it moves, and only the ref changes.
        try await git(["update-ref", "refs/heads/feature", f2])
        try await repo.moveBranch("feature", to: base, expecting: f2)
        let moved = try await git(["rev-parse", "feature"])
        XCTAssertEqual(moved, base)
        let current = try await git(["rev-parse", "--abbrev-ref", "HEAD"])
        XCTAssertEqual(current, "main")
        let status = try await git(["status", "--porcelain"])
        XCTAssertEqual(status, "")
    }

    func testABranchHeldByAnotherWorktreeIsRefused() async throws {
        try await buildBranches()
        let other = directory.deletingLastPathComponent().appendingPathComponent("wt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: other) }
        try await git(["worktree", "add", "-q", other.path, "feature"])
        let repo = try await repo()
        let f2 = try await git(["rev-parse", "feature"])
        let base = try await git(["rev-parse", "main~1"])
        do {
            try await repo.moveBranch("feature", to: base, expecting: f2)
            XCTFail("a worktree holds feature")
        } catch {
            XCTAssertTrue("\(error)".contains("worktree"), "\(error)")
        }
    }
}

extension GitOperationPreviewTests {
    func testRevalidationRefusesAPreviewWhoseBranchHasMoved() async throws {
        try await buildBranchesForRevalidation()
        let repo = try await repo()
        let preview = try await repo.previewMerge(source: "feature", into: "main")
        try await repo.revalidate(preview)
        try await git(["update-ref", "refs/heads/feature", try await git(["rev-parse", "main~1"])])
        do {
            try await repo.revalidate(preview)
            XCTFail("feature moved")
        } catch {
            XCTAssertTrue("\(error)".contains("feature moved since"), "\(error)")
        }
    }

    fileprivate func buildBranchesForRevalidation() async throws {
        try await commit("a.txt", "one\n", "base")
        try await git(["checkout", "-qb", "feature"])
        try await commit("b.txt", "b\n", "f1")
        try await git(["checkout", "-q", "main"])
        try await commit("a.txt", "one\ntwo\n", "m1")
    }
}
