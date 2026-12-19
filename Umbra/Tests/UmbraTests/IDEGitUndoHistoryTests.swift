import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

final class IDEGitUndoPresentationTests: XCTestCase {
    private func record(_ changes: [GitOperationRecord.BranchChange], headBefore: String? = nil, headAfter: String? = nil,
                        recovery: [String] = ["refs/umbra/recovery/x/0"], expiry: Date = Date().addingTimeInterval(5 * 86400)) -> GitOperationRecord {
        GitOperationRecord(
            date: Date(), title: "Reset", branchChanges: changes, headBefore: headBefore, headAfter: headAfter,
            headBranchBefore: "main", headBranchAfter: "main", recoveryRefs: recovery, expiry: expiry)
    }

    func testTheSummaryNamesWhatMovedAndWhere() {
        let moved = record([.init(name: "main", before: "aaaaaaaa1", after: "bbbbbbbb2")])
        XCTAssertEqual(IDEGitUndoPresentation.summary(moved), "main aaaaaaa → bbbbbbb")
        let deleted = record([.init(name: "topic", before: "cccccccc3", after: nil)])
        XCTAssertEqual(IDEGitUndoPresentation.summary(deleted), "topic deleted (was ccccccc)")
        let created = record([.init(name: "new", before: nil, after: "dddddddd4")])
        XCTAssertEqual(IDEGitUndoPresentation.summary(created), "new created at ddddddd")
        let many = record((0..<4).map { .init(name: "b\($0)", before: "a", after: "b") })
        XCTAssertTrue(IDEGitUndoPresentation.summary(many).hasSuffix("and 2 more"))
        XCTAssertEqual(IDEGitUndoPresentation.summary(record([], headBefore: "eeeeeeee5", headAfter: "ffffffff6")), "HEAD eeeeeee → fffffff")
    }

    func testTheStepsAreDescribedInPlainWords() {
        let lines = IDEGitUndoPresentation.lines(for: GitUndoAssessment(steps: [
            .resetCurrent(to: "1234567890"), .moveBranch(name: "topic", from: "a", to: "abcdef012"),
            .createBranch(name: "gone", at: "fedcba987"), .deleteBranch(name: "tmp", expecting: "x"),
        ], blockers: [], warnings: []))
        XCTAssertEqual(lines, [
            "Move the current branch back to 1234567. Uncommitted changes stay.",
            "Move topic back to abcdef0.",
            "Bring gone back at fedcba9.",
            "Remove tmp, which this created.",
        ])
    }

    func testTheRecoveryNoteSaysHowLongThePointIsKept() {
        let now = Date()
        XCTAssertEqual(IDEGitUndoPresentation.recoveryNote(record([], expiry: now.addingTimeInterval(5 * 86400 - 60)), now: now), "Kept for 5 more days")
        XCTAssertEqual(IDEGitUndoPresentation.recoveryNote(record([], expiry: now.addingTimeInterval(3600)), now: now), "Kept for another day")
        XCTAssertEqual(IDEGitUndoPresentation.recoveryNote(record([], recovery: []), now: now), "Recovery point expired")
        var undone = record([])
        undone.undoneAt = now
        XCTAssertEqual(IDEGitUndoPresentation.recoveryNote(undone, now: now), "Undone")
    }

    func testAFreshEntryIsJustNowNotInTheFuture() {
        let now = Date()
        XCTAssertEqual(IDEGitUndoPresentation.when(now, now: now), "just now")
        XCTAssertEqual(IDEGitUndoPresentation.when(now.addingTimeInterval(-30), now: now), "just now")
        XCTAssertTrue(IDEGitUndoPresentation.when(now.addingTimeInterval(-3 * 3600), now: now).contains("hours ago"))
    }

    func testTheNoteSaysWhenNoBackupWasKept() {
        let unbacked = GitOperationRecord(
            date: Date(), title: "Reset", branchChanges: [], headBefore: "a", headAfter: "b",
            headBranchBefore: "main", headBranchAfter: "main", recoveryRefs: [], expiry: Date(), backupKept: false)
        XCTAssertTrue(IDEGitUndoPresentation.recoveryNote(unbacked).hasPrefix("No backup kept"))
    }

    func testBackupsAreOffUnlessTheUserTurnsThemOn() {
        let saved = UserDefaults.standard.object(forKey: IDEGitPreferences.keepsRecoveryReferencesKey)
        defer { UserDefaults.standard.set(saved, forKey: IDEGitPreferences.keepsRecoveryReferencesKey) }
        UserDefaults.standard.removeObject(forKey: IDEGitPreferences.keepsRecoveryReferencesKey)
        XCTAssertFalse(IDEGitPreferences.keepsRecoveryReferences)
        IDEGitPreferences.keepsRecoveryReferences = true
        XCTAssertTrue(IDEGitPreferences.keepsRecoveryReferences)
    }

    func testTheRetentionPreferenceStaysInRange() {
        let saved = UserDefaults.standard.object(forKey: IDEGitPreferences.recoveryRetentionKey)
        defer { UserDefaults.standard.set(saved, forKey: IDEGitPreferences.recoveryRetentionKey) }
        UserDefaults.standard.removeObject(forKey: IDEGitPreferences.recoveryRetentionKey)
        XCTAssertEqual(IDEGitPreferences.recoveryRetentionDays, 30)
        IDEGitPreferences.recoveryRetentionDays = 0
        XCTAssertEqual(IDEGitPreferences.recoveryRetentionDays, 1)
        IDEGitPreferences.recoveryRetentionDays = 9999
        XCTAssertEqual(IDEGitPreferences.recoveryRetentionDays, 365)
    }
}

/// The undo history through the model, over a real repository.
@MainActor
final class IDEGitUndoHistoryModelTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        IDEWorkspace.isSessionPersistenceEnabled = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-undo-model-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = true
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    @discardableResult
    private func git(_ args: String...) async throws -> String {
        try await runner.run(args, in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ name: String, _ text: String, _ message: String) async throws {
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        try await git("add", name)
        try await git("commit", "-q", "-m", message)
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

    func testAResetIsJournaledAndUndoneThroughTheSheet() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let two = try await git("rev-parse", "HEAD")
        let one = try await git("rev-parse", "HEAD~1")
        let model = try await loadedModel()
        model.reset(to: one, mode: .hard)
        try await waitUntil("the journal entry") { model.operationJournal.first?.title == "Reset" }
        let record = try XCTUnwrap(model.operationJournal.first)
        XCTAssertEqual(record.branchChanges.first?.before, two)
        try await waitUntil("its assessment") { model.undoAssessments[record.id] != nil }
        XCTAssertEqual(model.undoAssessments[record.id]?.isAvailable, true)

        model.requestUndo(record)
        try await waitUntil("the undo sheet") { if case .undo? = model.sheets.current { true } else { false } }
        guard case .undo(let request)? = model.sheets.current else { return XCTFail("no sheet") }
        XCTAssertTrue(request.assessment.isAvailable)
        model.sheets.finish(model.sheets.current!.id)
        model.performUndo(request.record)
        try await waitUntil("HEAD back at two") { model.commits.first?.hash == two }
        let head = try await git("rev-parse", "HEAD")
        XCTAssertEqual(head, two)
        try await waitUntil("the undo to be recorded") {
            model.operationJournal.contains { $0.title == "Undo: Reset" } && model.operationJournal.contains { $0.undoneAt != nil }
        }
    }

    func testAnUndoThatIsBlockedExplainsItselfAndOffersARecoveryBranch() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let two = try await git("rev-parse", "HEAD")
        let one = try await git("rev-parse", "HEAD~1")
        let model = try await loadedModel()
        model.reset(to: one, mode: .hard)
        try await waitUntil("the journal entry") { model.operationJournal.first?.title == "Reset" }
        let record = try XCTUnwrap(model.operationJournal.first)
        // Somebody commits in a terminal.
        try await commit("b.txt", "b\n", "from a terminal")

        model.requestUndo(record)
        try await waitUntil("the undo sheet") { if case .undo? = model.sheets.current { true } else { false } }
        guard case .undo(let request)? = model.sheets.current else { return XCTFail("no sheet") }
        XCTAssertFalse(request.assessment.isAvailable)
        XCTAssertTrue(request.assessment.blockers.contains { $0.contains("main has moved") })
        model.sheets.finish(model.sheets.current!.id)

        model.requestRecoveryBranch(for: record)
        guard case .textPrompt(let prompt)? = model.sheets.current else { return XCTFail("no prompt") }
        XCTAssertTrue(prompt.initial.hasPrefix("recovered-"))
        model.sheets.finish(model.sheets.current!.id)
        prompt.action("saved-two")
        try await waitUntil("the recovery branch") { model.branchInfos.contains { $0.name == "saved-two" } }
        let saved = try await git("rev-parse", "saved-two")
        XCTAssertEqual(saved, two)
        let current = try await git("log", "-1", "--format=%s")
        XCTAssertEqual(current, "from a terminal", "the branch you are on is untouched")
    }

    func testWithBackupsOffNothingIsWrittenToTheRepositoryButUndoStillWorks() async throws {
        let saved = UserDefaults.standard.object(forKey: IDEGitPreferences.keepsRecoveryReferencesKey)
        defer { UserDefaults.standard.set(saved, forKey: IDEGitPreferences.keepsRecoveryReferencesKey) }
        UserDefaults.standard.removeObject(forKey: IDEGitPreferences.keepsRecoveryReferencesKey)
        try await commit("a.txt", "1\n", "one")
        try await git("checkout", "-qb", "topic")
        try await commit("t.txt", "t\n", "topic work")
        let tip = try await git("rev-parse", "HEAD")
        try await git("checkout", "-q", "main")
        let model = try await loadedModel()
        model.deleteBranch("topic", force: true)
        try await waitUntil("the journal entry") { model.operationJournal.first?.title == "Delete branch topic" }
        let record = try XCTUnwrap(model.operationJournal.first)
        XCTAssertTrue(record.recoveryRefs.isEmpty)
        let refs = try await git("for-each-ref", "refs/umbra")
        XCTAssertEqual(refs, "")
        model.performUndo(record)
        try await waitUntil("topic back") { model.branchInfos.contains { $0.name == "topic" } }
        let restored = try await git("rev-parse", "topic")
        XCTAssertEqual(restored, tip)
    }

    func testDeletingABranchCanBeUndoneAndTheOldCommitStaysOutOfTheGraph() async throws {
        let saved = UserDefaults.standard.object(forKey: IDEGitPreferences.keepsRecoveryReferencesKey)
        defer { UserDefaults.standard.set(saved, forKey: IDEGitPreferences.keepsRecoveryReferencesKey) }
        IDEGitPreferences.keepsRecoveryReferences = true
        try await commit("a.txt", "1\n", "one")
        try await git("checkout", "-qb", "topic")
        try await commit("t.txt", "t\n", "topic work")
        let tip = try await git("rev-parse", "HEAD")
        try await git("checkout", "-q", "main")
        let model = try await loadedModel()
        model.deleteBranch("topic", force: true)
        try await waitUntil("the journal entry") { model.operationJournal.first?.title == "Delete branch topic" }
        let record = try XCTUnwrap(model.operationJournal.first)
        XCTAssertEqual(record.branchChanges.first?.before, tip)
        XCTAssertFalse(record.recoveryRefs.isEmpty)
        // The graph shows main only: the recovery reference is not a branch.
        let repo = try XCTUnwrap(model.repository)
        let shown = try await repo.log(scope: .all).map(\.subject)
        XCTAssertEqual(shown, ["one"])

        model.performUndo(record)
        try await waitUntil("topic back") { model.branchInfos.contains { $0.name == "topic" } }
        let restored = try await git("rev-parse", "topic")
        XCTAssertEqual(restored, tip)
    }

    func testTheReflogListsWhatHappened() async throws {
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        let model = try await loadedModel()
        model.loadReflog()
        try await waitUntil("the reflog") { model.reflogEntries.count >= 2 }
        XCTAssertEqual(model.reflogEntries.first?.subject, "two")
        XCTAssertTrue(model.reflogEntries.first?.message.hasPrefix("commit") == true)
    }
}
