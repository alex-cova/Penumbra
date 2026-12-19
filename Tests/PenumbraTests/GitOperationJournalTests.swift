import XCTest
@testable import GitIntelligence

/// The operation journal, recovery references, guarded undo and the reflog, against real git.
final class GitOperationJournalTests: XCTestCase {
    private var directory: URL!
    private let runner = SystemGitRunner()
    private let week: TimeInterval = 7 * 24 * 3600

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-journal-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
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
    private func git(_ args: String...) async throws -> String {
        try await runner.run(args, in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ file: String, _ text: String, _ message: String) async throws {
        try text.write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await git("add", file)
        try await git("commit", "-qm", message)
    }

    private func repo() async throws -> GitRepository {
        let found = await GitRepository.discover(from: directory)
        return try XCTUnwrap(found)
    }

    private func firstRecord(_ repo: GitRepository) async throws -> GitOperationRecord {
        let all = await records(repo)
        return try XCTUnwrap(all.first)
    }

    private func records(_ repo: GitRepository) async -> [GitOperationRecord] {
        await repo.operationJournal().records()
    }

    // MARK: Recording

    func testAnOperationThatMovedTheBranchIsRecordedWithRecoveryReferences() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        let before = try await git("rev-parse", "HEAD")
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let all = await records(repo)
        let record = try XCTUnwrap(all.first)
        XCTAssertEqual(record.title, "Reset")
        let after = try await git("rev-parse", "HEAD")
        XCTAssertEqual(record.branchChanges, [.init(name: "main", before: before, after: after)])
        XCTAssertEqual(record.recoveryRefs.count, 1)
        let kept = try await git("rev-parse", record.recoveryRefs[0])
        XCTAssertEqual(kept, before, "the commit the reset left behind stays reachable")
    }

    func testAnOperationThatChangedNothingWritesNoRecord() async throws {
        try await commit("a.txt", "1\n", "one")
        let repo = try await repo()
        try await repo.journaled("Nothing", retention: week) {}
        let all = await records(repo)
        XCTAssertTrue(all.isEmpty)
    }

    func testAnOperationThatStopsOnConflictsIsNotRecordedUntilItFinishes() async throws {
        try await commit("a.txt", "base\n", "base")
        try await git("checkout", "-qb", "side")
        try await commit("a.txt", "side\n", "side")
        try await git("checkout", "-q", "main")
        try await commit("a.txt", "main\n", "main")
        let repo = try await repo()
        _ = try? await repo.journaled("Merge", retention: week) { try await repo.merge("side", noFastForward: false) }
        XCTAssertNotNil(repo.state().operation)
        let during = await records(repo)
        XCTAssertTrue(during.isEmpty, "the merge is still waiting for the user")
    }

    func testRecoveryReferencesAreNotPartOfTheGraph() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let shown = try await repo.log(scope: .all).map(\.subject)
        XCTAssertEqual(shown, ["one"], "the dropped commit is kept, but not drawn")
        let count = try await repo.commitCount(scope: .all)
        XCTAssertEqual(count, 1)
        let commit = try await repo.log(scope: .all).first
        XCTAssertFalse((commit?.refs ?? []).contains { $0.name.contains("umbra") })
    }

    // MARK: Undo

    func testUndoingAResetOfTheCurrentBranchRestoresItAndKeepsLaterEditsSafe() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        let before = try await git("rev-parse", "HEAD")
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        let assessment = await repo.assessUndo(record)
        XCTAssertTrue(assessment.isAvailable, "\(assessment.blockers)")
        try await repo.undo(record)
        let head = try await git("rev-parse", "HEAD")
        XCTAssertEqual(head, before)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("a.txt")), "2\n")
        let marked = try await firstRecord(repo)
        XCTAssertNotNil(marked.undoneAt)
        let again = await repo.assessUndo(marked)
        XCTAssertFalse(again.isAvailable, "it cannot be undone twice")
    }

    func testUndoIsRefusedWhenTheBranchMovedOutsideUmbra() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        try await commit("b.txt", "b\n", "typed in a terminal")
        let assessment = await repo.assessUndo(record)
        XCTAssertFalse(assessment.isAvailable)
        XCTAssertTrue(assessment.blockers.contains { $0.contains("main has moved") }, "\(assessment.blockers)")
        do {
            try await repo.undo(record)
            XCTFail("undo should refuse")
        } catch {}
        let log = try await git("log", "--format=%s")
        XCTAssertEqual(log.split(separator: "\n").first, "typed in a terminal")
    }

    func testUndoIsRefusedWhenUncommittedChangesWouldBeOverwritten() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        try "my work\n".write(to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let assessment = await repo.assessUndo(record)
        XCTAssertFalse(assessment.isAvailable)
        XCTAssertTrue(assessment.blockers.contains { $0.contains("a.txt") && $0.contains("uncommitted") }, "\(assessment.blockers)")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("a.txt")), "my work\n")
    }

    func testUnrelatedUncommittedWorkSurvivesAnUndo() async throws {
        try await commit("stable.txt", "s\n", "stable")
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        // stable.txt is the same in both states, so editing it is not in the way; an untracked file isn't either.
        try "my edit\n".write(to: directory.appendingPathComponent("stable.txt"), atomically: true, encoding: .utf8)
        try "other\n".write(to: directory.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8)
        let ok = await repo.assessUndo(record)
        XCTAssertTrue(ok.isAvailable, "\(ok.blockers)")
        try await repo.undo(record)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("stable.txt")), "my edit\n")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("other.txt")), "other\n")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("a.txt")), "2\n")
    }

    func testUndoingABranchDeletionBringsItBack() async throws {
        try await commit("a.txt", "1\n", "one")
        try await git("checkout", "-qb", "feature")
        try await commit("f.txt", "f\n", "feature work")
        let tip = try await git("rev-parse", "HEAD")
        try await git("checkout", "-q", "main")
        let repo = try await repo()
        try await repo.journaled("Delete branch", retention: week) { _ = try await repo.deleteBranch("feature", force: true) }
        let record = try await firstRecord(repo)
        XCTAssertEqual(record.branchChanges, [.init(name: "feature", before: tip, after: nil)])
        try await repo.undo(record)
        let restored = try await git("rev-parse", "feature")
        XCTAssertEqual(restored, tip)
    }

    func testUndoingAMoveOfAnotherBranchDoesNotTouchTheCheckedOutOne() async throws {
        try await commit("a.txt", "1\n", "one")
        try await git("branch", "topic")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        let main = try await git("rev-parse", "main")
        let topic = try await git("rev-parse", "topic")
        try await repo.journaled("Move branch", retention: week) {
            try await repo.moveBranch("topic", to: main, expecting: topic)
        }
        let record = try await firstRecord(repo)
        try await repo.undo(record)
        let now = try await git("rev-parse", "topic")
        XCTAssertEqual(now, topic)
        let current = try await git("rev-parse", "main")
        XCTAssertEqual(current, main)
    }

    func testAMergeThatFinishedCanBeUndone() async throws {
        try await commit("a.txt", "1\n", "one")
        try await git("checkout", "-qb", "side")
        try await commit("s.txt", "s\n", "side")
        try await git("checkout", "-q", "main")
        try await commit("m.txt", "m\n", "main")
        let repo = try await repo()
        let before = try await git("rev-parse", "main")
        try await repo.journaled("Merge", retention: week) { _ = try await repo.merge("side", noFastForward: false) }
        let record = try await firstRecord(repo)
        XCTAssertEqual(record.branchChanges.first?.before, before)
        try await repo.undo(record)
        let head = try await git("rev-parse", "HEAD")
        XCTAssertEqual(head, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("s.txt").path))
    }

    func testAPushedResultWarnsButStaysUndoable() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let bare = directory.deletingLastPathComponent().appendingPathComponent("bare-\(UUID().uuidString).git")
        defer { try? FileManager.default.removeItem(at: bare) }
        _ = try await runner.run(["init", "-q", "--bare", bare.path], in: directory)
        try await git("remote", "add", "origin", bare.path)
        try await git("push", "-q", "origin", "main")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: week) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        let assessment = await repo.assessUndo(record)
        // The record's *after* (one) is on origin; undoing moves back to two, which origin also has.
        XCTAssertTrue(assessment.isAvailable, "\(assessment.blockers)")
        XCTAssertTrue(assessment.warnings.contains { $0.contains("origin/main") }, "\(assessment.warnings)")
    }

    // MARK: No backup

    func testWithoutRetentionNothingIsWrittenToTheRepositoryRefs() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        let two = try await git("rev-parse", "HEAD")
        try await repo.journaled("Reset", retention: nil) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        XCTAssertEqual(record.backupKept, false)
        XCTAssertFalse(record.isBackedUp)
        XCTAssertTrue(record.recoveryRefs.isEmpty)
        let refs = try await git("for-each-ref", "refs/umbra")
        XCTAssertEqual(refs, "", "no reference of Umbra's own appears in the repository")
        let all = try await git("for-each-ref", "--format=%(refname)")
        XCTAssertEqual(all, "refs/heads/main")
        // The record and undo still work while git has the commit (the reflog keeps it).
        let assessment = await repo.assessUndo(record)
        XCTAssertTrue(assessment.isAvailable, "\(assessment.blockers)")
        try await repo.undo(record)
        let head = try await git("rev-parse", "HEAD")
        XCTAssertEqual(head, two)
    }

    func testWithoutABackupACollectedCommitSaysSoPlainly() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: nil) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        try await git("reflog", "expire", "--expire=now", "--all")
        try await git("gc", "-q", "--prune=now")
        let record = try await firstRecord(repo)
        let assessment = await repo.assessUndo(record)
        XCTAssertFalse(assessment.isAvailable)
        XCTAssertTrue(assessment.blockers.contains { $0.contains("no backup reference was kept") }, "\(assessment.blockers)")
    }

    func testARecordWrittenBeforeTheChoiceExistedCountsAsBackedUp() throws {
        let json = """
        [{"id":"\(UUID().uuidString)","date":0,"title":"Reset","branchChanges":[],"headBefore":"a","headAfter":"b",
          "recoveryRefs":["refs/umbra/recovery/x/0"],"expiry":100}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let records = try decoder.decode([GitOperationRecord].self, from: Data(json.utf8))
        XCTAssertNil(records[0].backupKept)
        XCTAssertTrue(records[0].isBackedUp)
    }

    // MARK: Retention

    func testExpiredRecoveryReferencesAreRemovedButTheRecordStays() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: 60) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        let record = try await firstRecord(repo)
        let refName = try XCTUnwrap(record.recoveryRefs.first)
        let notYet = await repo.pruneRecovery(now: Date())
        XCTAssertEqual(notYet, 0)
        let removed = await repo.pruneRecovery(now: Date().addingTimeInterval(3600))
        XCTAssertEqual(removed, 1)
        let refs = try await git("for-each-ref", refName)
        XCTAssertEqual(refs, "")
        let remaining = try await firstRecord(repo)
        XCTAssertTrue(remaining.recoveryRefs.isEmpty)
    }

    func testUndoSaysSoWhenTheOldCommitIsGone() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let repo = try await repo()
        try await repo.journaled("Reset", retention: 60) { _ = try await repo.reset(to: "HEAD~1", mode: .hard) }
        _ = await repo.pruneRecovery(now: Date().addingTimeInterval(3600))
        try await git("reflog", "expire", "--expire=now", "--all")
        try await git("gc", "-q", "--prune=now")
        let record = try await firstRecord(repo)
        let assessment = await repo.assessUndo(record)
        XCTAssertFalse(assessment.isAvailable)
        XCTAssertTrue(assessment.blockers.contains { $0.contains("no longer in the repository") }, "\(assessment.blockers)")
    }

    func testTheJournalSetsAsideAFileItCannotRead() async throws {
        let dir = directory.appendingPathComponent("j", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "not json".write(to: dir.appendingPathComponent("operation-journal.json"), atomically: true, encoding: .utf8)
        let journal = GitOperationJournal(directory: dir)
        let loaded = await journal.records()
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("operation-journal.damaged.json").path))
    }

    // MARK: Reflog

    func testTheReflogListsHeadMovesNewestFirst() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        try await git("checkout", "-q", "-b", "other")
        let repo = try await repo()
        let entries = try await repo.reflog()
        XCTAssertEqual(entries.first?.message.hasPrefix("checkout"), true)
        XCTAssertTrue(entries.contains { $0.message.hasPrefix("commit") && $0.subject == "one" })
        XCTAssertEqual(entries.map(\.index), Array(entries.indices))
        XCTAssertTrue(entries.allSatisfy { $0.date.timeIntervalSince1970 > 1_000_000_000 })
    }

    func testAReflogOfAnOptionLookingNameIsRefused() async throws {
        try await commit("a.txt", "1\n", "one")
        let repo = try await repo()
        do { _ = try await repo.reflog("--all"); XCTFail("refused") } catch {}
    }
}
