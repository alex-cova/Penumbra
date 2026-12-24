import GitIntelligence
import XCTest
@testable import Umbra

final class IDEGitDropRulesTests: XCTestCase {
    func testOperandsRoundTripThroughTheirPayload() {
        for operand in [IDEGitOperand.commit("abc1234"), .localBranch("feature/login"), .remoteBranch("origin/main")] {
            XCTAssertEqual(IDEGitOperand(payload: operand.payload), operand)
        }
        XCTAssertNil(IDEGitOperand(payload: "just text"))
        XCTAssertNil(IDEGitOperand(payload: IDEGitOperand.prefix + "local:"))
        XCTAssertNil(IDEGitOperand(payload: IDEGitOperand.prefix + "local:--force"), "an option-looking name is not a branch")
        XCTAssertNil(IDEGitOperand(payload: IDEGitOperand.prefix + "tag:v1"))
    }

    func testABranchOnABranchOffersMergeAndRebaseWithExplicitSides() {
        let actions = IDEGitDropAction.actions(dragging: .localBranch("feature"), onto: .localBranch("main"))
        XCTAssertEqual(actions, [.merge(source: "feature", into: "main"), .rebase(branch: "feature", onto: "main")])
        XCTAssertEqual(actions.map(\.title), ["Merge feature into main…", "Rebase feature onto main…"])
    }

    func testARemoteBranchOnALocalOneMergesItInOrRebasesTheLocalOntoIt() {
        XCTAssertEqual(
            IDEGitDropAction.actions(dragging: .remoteBranch("origin/main"), onto: .localBranch("main")),
            [.merge(source: "origin/main", into: "main"), .rebase(branch: "main", onto: "origin/main")]
        )
    }

    func testACommitOnABranchCherryPicksAndABranchOnACommitMovesIt() {
        XCTAssertEqual(IDEGitDropAction.actions(dragging: .commit("abc1234def"), onto: .localBranch("main")),
                       [.cherryPick(commit: "abc1234def", onto: "main")])
        XCTAssertEqual(IDEGitDropAction.actions(dragging: .localBranch("feature"), onto: .commit("abc1234def")),
                       [.moveBranch("feature", to: "abc1234def")])
    }

    func testNothingElseIsADropTarget() {
        XCTAssertTrue(IDEGitDropAction.actions(dragging: .localBranch("a"), onto: .localBranch("a")).isEmpty)
        XCTAssertTrue(IDEGitDropAction.actions(dragging: .commit("a"), onto: .commit("b")).isEmpty)
        XCTAssertTrue(IDEGitDropAction.actions(dragging: .localBranch("a"), onto: .remoteBranch("origin/a")).isEmpty)
        XCTAssertTrue(IDEGitDropAction.actions(dragging: .commit("a"), onto: .remoteBranch("origin/a")).isEmpty)
    }
}

final class IDEGitOperationSummaryTests: XCTestCase {
    private let hashA = String(repeating: "a", count: 40)
    private let hashB = String(repeating: "b", count: 40)

    private func commit(_ subject: String) -> GitCommit {
        GitCommit(hash: String(repeating: "c", count: 40), parents: [hashA], author: "T", email: "t@e.com",
                  date: Date(), refs: [], subject: subject)
    }

    private func preview(_ kind: GitOperationPreview.Kind, source: String = "feature", destination: String = "main",
                         configure: (inout GitOperationPreview) -> Void = { _ in }) -> GitOperationPreview {
        var value = GitOperationPreview(kind: kind, sourceName: source, destinationName: destination,
                                        sourceHash: hashA, destinationHash: hashB)
        value.commits = [commit("f1")]
        value.commitCount = 3
        value.conflictedFiles = []
        configure(&value)
        return value
    }

    func testACleanMergeSaysWhatItAddsAndThatNothingConflicts() {
        let summary = IDEGitOperationSummary(preview(.merge), currentBranch: "main", hasLocalChanges: false)
        XCTAssertEqual(summary.title, "Merge feature into main")
        XCTAssertTrue(summary.facts.contains("3 commits from feature are added to main with a merge commit."), "\(summary.facts)")
        XCTAssertTrue(summary.facts.contains("No conflicts predicted."))
        XCTAssertTrue(summary.canConfirm)
        XCTAssertFalse(summary.isDestructive)
        XCTAssertTrue(summary.warnings.isEmpty)
    }

    func testAMergeIntoAnotherBranchSaysItChecksItOutAndWarnsAboutLocalChanges() {
        let summary = IDEGitOperationSummary(preview(.merge), currentBranch: "feature", hasLocalChanges: true)
        XCTAssertTrue(summary.facts.contains("This checks out main first."))
        XCTAssertEqual(summary.warnings.count, 1)
        XCTAssertTrue(summary.warnings[0].contains("uncommitted changes"))
    }

    func testPredictedConflictsAreListedAndCapped() {
        let files = (1...12).map { "f\($0).txt" }
        let summary = IDEGitOperationSummary(preview(.merge) { $0.conflictedFiles = files }, currentBranch: "main", hasLocalChanges: false)
        XCTAssertEqual(summary.conflictFiles.count, IDEGitOperationSummary.conflictListLimit)
        XCTAssertTrue(summary.warnings.contains { $0.hasPrefix("12 files would conflict") }, "\(summary.warnings)")
        XCTAssertTrue(summary.canConfirm, "a conflict is a consequence, not a refusal")
    }

    func testAnUnknownConflictStateIsSaidSo() {
        let summary = IDEGitOperationSummary(preview(.merge) { $0.conflictedFiles = nil }, currentBranch: "main", hasLocalChanges: false)
        XCTAssertTrue(summary.warnings.contains("Git could not predict conflicts here."))
    }

    func testAFastForwardAndAnUpToDateMerge() {
        let forward = IDEGitOperationSummary(preview(.merge) { $0.isFastForward = true }, currentBranch: "main", hasLocalChanges: false)
        XCTAssertTrue(forward.facts[0].hasPrefix("Fast-forward"))
        let same = IDEGitOperationSummary(preview(.merge) { $0.isUpToDate = true }, currentBranch: "main", hasLocalChanges: false)
        XCTAssertFalse(same.canConfirm)
    }

    func testARebaseOfPublishedCommitsIsDestructiveAndNamesTheRemote() {
        let summary = IDEGitOperationSummary(
            preview(.rebase) { $0.publishedOn = ["origin/feature"]; $0.conflictsAreApproximate = true },
            currentBranch: "feature", hasLocalChanges: false)
        XCTAssertTrue(summary.isDestructive)
        XCTAssertTrue(summary.warnings.contains { $0.contains("origin/feature") && $0.contains("force push") })
        XCTAssertTrue(summary.facts.contains { $0.contains("an estimate") })
    }

    func testRewindingABranchLeavesCommitsBehindAndIsDestructive() {
        let summary = IDEGitOperationSummary(
            preview(.moveBranch, destination: hashB) { $0.droppedCount = 2; $0.commitCount = 0 },
            currentBranch: "main", hasLocalChanges: true)
        XCTAssertTrue(summary.isDestructive)
        XCTAssertTrue(summary.facts[0].contains("2 commits only feature reaches"), "\(summary.facts)")
        XCTAssertFalse(summary.facts.contains { $0.contains("checks out") }, "moving a ref needs no checkout")
        XCTAssertTrue(summary.warnings.isEmpty, "local changes are untouched by a ref move")
    }

    func testMovingTheCheckedOutBranchCannotBeConfirmed() {
        let summary = IDEGitOperationSummary(
            preview(.moveBranch, source: "main") { $0.notes = ["main is checked out: moving it would change your working tree, so use Reset instead."] },
            currentBranch: "main", hasLocalChanges: false)
        XCTAssertFalse(summary.canConfirm)
        XCTAssertTrue(summary.warnings.contains { $0.contains("checked out") })
    }

    func testACherryPickNamesTheCommitAndTheDestination() {
        let summary = IDEGitOperationSummary(preview(.cherryPick, source: hashA) { $0.commitCount = 1 },
                                             currentBranch: "main", hasLocalChanges: false)
        XCTAssertEqual(summary.title, "Cherry-pick aaaaaaa onto main")
        XCTAssertTrue(summary.facts[0].contains("“f1”"))
    }
}

/// The drag and menu operations through the model, over a real repository.
@MainActor
final class IDEGitVisualOperationsModelTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        IDEWorkspace.isSessionPersistenceEnabled = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-visual-ops-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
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

    /// main: base, m1.  feature (from base): f1.  other (from base): o1.
    private func build() async throws {
        try await commit("a.txt", "one\n", "base")
        try await git("checkout", "-qb", "feature")
        try await commit("b.txt", "b\n", "f1")
        try await git("checkout", "-q", "main")
        try await git("checkout", "-qb", "other", "main")
        try await commit("o.txt", "o\n", "o1")
        try await git("checkout", "-q", "main")
        try await commit("a.txt", "one\ntwo\n", "m1")
    }

    private func presentedRequest(_ model: IDEGitStatusModel) async throws -> IDEGitOperationRequest {
        try await waitUntil("the preview sheet") { if case .operation? = model.sheets.current { true } else { false } }
        guard case .operation(let request)? = model.sheets.current else { throw TestFailure("no sheet") }
        return request
    }

    func testDraggingABranchOnAnotherPreviewsThenMergesOnConfirm() async throws {
        try await build()
        let model = try await loadedModel()
        model.begin(.merge(source: "feature", into: "main"))
        let request = try await presentedRequest(model)
        XCTAssertEqual(request.summary.title, "Merge feature into main")
        XCTAssertEqual(request.preview.conflictedFiles, [])
        XCTAssertTrue(request.summary.canConfirm)
        // Looking changed nothing.
        let before = try await git("rev-parse", "HEAD")
        XCTAssertEqual(before, request.preview.destinationHash)

        model.sheets.finish(model.sheets.current!.id)
        model.perform(request.preview)
        try await waitUntil("the merge commit") { model.commits.first?.parents.count == 2 }
        let parents = try await git("log", "-1", "--format=%P")
        XCTAssertEqual(parents.split(separator: " ").count, 2)
    }

    func testCherryPickingOntoAnotherBranchChecksItOutFirst() async throws {
        try await build()
        let model = try await loadedModel()
        let f1 = try await git("rev-parse", "feature")
        model.begin(.cherryPick(commit: f1, onto: "other"))
        let request = try await presentedRequest(model)
        XCTAssertTrue(request.summary.facts.contains("This checks out other first."), "\(request.summary.facts)")
        model.sheets.finish(model.sheets.current!.id)
        model.perform(request.preview)
        // Counted, not looked for at the top: Git dates commits to the second, and m1 is listed first when it shares one.
        try await waitUntil("other checked out with the commit") {
            model.currentBranch == "other" && model.commits.filter { $0.subject == "f1" }.count == 2
        }
        let subjects = try await git("log", "--format=%s", "-3")
        XCTAssertEqual(subjects.split(separator: "\n").map(String.init), ["f1", "o1", "base"])
    }

    func testMovingABranchOnlyMovesTheReference() async throws {
        try await build()
        let model = try await loadedModel()
        let m1 = try await git("rev-parse", "main")
        model.begin(.moveBranch("other", to: m1))
        let request = try await presentedRequest(model)
        XCTAssertTrue(request.summary.isDestructive, "o1 is left behind")
        model.sheets.finish(model.sheets.current!.id)
        model.perform(request.preview)
        try await waitUntil("the branch moved") { model.actionStatus.hasPrefix("Moved other") }
        let other = try await git("rev-parse", "other")
        XCTAssertEqual(other, m1)
        let branch = try await git("rev-parse", "--abbrev-ref", "HEAD")
        XCTAssertEqual(branch, "main", "the checked-out branch stays")
    }

    func testABranchThatMovedAfterThePreviewRefusesTheOperation() async throws {
        try await build()
        let model = try await loadedModel()
        model.begin(.merge(source: "feature", into: "main"))
        let request = try await presentedRequest(model)
        model.sheets.finish(model.sheets.current!.id)
        // Someone moves `feature` in a terminal while the sheet is open.
        let base = try await git("rev-parse", "main~1")
        try await git("update-ref", "refs/heads/feature", base)
        model.perform(request.preview)
        try await waitUntil("the refusal") { model.actionFailed && model.actionStatus.contains("moved since") }
        let head = try await git("rev-parse", "HEAD")
        XCTAssertEqual(head, request.preview.destinationHash, "nothing was merged")
    }

    func testAnOperationThatCannotChangeAnythingSaysSoInsteadOfOpeningASheet() async throws {
        try await build()
        let model = try await loadedModel()
        model.begin(.moveBranch("main", to: "no-such-commit"))
        try await waitUntil("the failure") { model.actionFailed }
        XCTAssertNil(model.sheets.current)
    }
}
