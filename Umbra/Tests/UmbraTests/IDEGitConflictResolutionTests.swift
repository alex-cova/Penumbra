import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

final class IDEGitConflictKindTests: XCTestCase {
    func testEveryUnmergedCodePairIsRecognised() {
        let cases: [(Character, Character, IDEGitConflictKind)] = [
            ("U", "U", .bothModified), ("A", "A", .bothAdded), ("D", "U", .deletedByUs), ("U", "D", .deletedByThem),
            ("A", "U", .addedByUs), ("U", "A", .addedByThem), ("D", "D", .bothDeleted),
        ]
        for (index, worktree, expected) in cases {
            XCTAssertEqual(IDEGitConflictKind(indexCode: index, worktreeCode: worktree), expected, "\(index)\(worktree)")
        }
    }

    func testOnlyAFileBothSidesHaveOffersAMerge() {
        XCTAssertTrue(IDEGitConflictKind.bothModified.canMerge)
        XCTAssertTrue(IDEGitConflictKind.bothAdded.canMerge)
        for kind in [IDEGitConflictKind.deletedByUs, .deletedByThem, .addedByUs, .addedByThem, .bothDeleted] {
            XCTAssertFalse(kind.canMerge, "\(kind)")
        }
    }

    func testTheLabelsSayWhatTakingASideDoesToTheFile() {
        // Yours is stage 2, theirs stage 3: whichever side lacks the file deletes it.
        XCTAssertEqual(IDEGitConflictKind.deletedByUs.yoursLabel, "Delete File")
        XCTAssertEqual(IDEGitConflictKind.deletedByUs.theirsLabel, "Keep Their Version")
        XCTAssertEqual(IDEGitConflictKind.deletedByThem.yoursLabel, "Keep Your Version")
        XCTAssertEqual(IDEGitConflictKind.deletedByThem.theirsLabel, "Delete File")
        XCTAssertEqual(IDEGitConflictKind.addedByUs.yoursLabel, "Keep Added File")
        XCTAssertEqual(IDEGitConflictKind.addedByUs.theirsLabel, "Delete File")
        XCTAssertEqual(IDEGitConflictKind.addedByThem.yoursLabel, "Delete File")
        XCTAssertEqual(IDEGitConflictKind.addedByThem.theirsLabel, "Keep Added File")
        XCTAssertTrue(IDEGitConflictKind.bothDeleted.hasOneAnswer)
        XCTAssertNil(IDEGitConflictKind.bothModified.summary)
        XCTAssertNotNil(IDEGitConflictKind.deletedByUs.summary)
    }

    func testARebaseBannerShowsHowFarItIs() {
        let rebase = GitOperationState(kind: .rebase, step: 3, total: 4, onto: "abcdef0123", branch: "topic")
        let presentation = IDEGitOperationPresentation(operation: rebase, currentBranch: "topic")
        XCTAssertEqual(presentation.progress, "3 of 4")
        XCTAssertEqual(presentation.fraction, 0.5, "two of four steps are done")
        let merge = IDEGitOperationPresentation(operation: GitOperationState(kind: .merge), currentBranch: "main")
        XCTAssertNil(merge.fraction)
    }
}

/// Keeping both sides of a conflict, through a real merge session.
@MainActor
final class IDEMergeAcceptBothTests: XCTestCase {
    private func loadedSession(base: String, left: String, right: String) async throws -> IDEMergeSession {
        let session = IDEMergeSession(request: IDEMergeRequest(
            path: "/tmp/f.txt", relativePath: "f.txt", leftTitle: "L", rightTitle: "R", tabTitle: "f.txt"))
        session.loadContent = { revision in
            switch revision {
            case .stage(1): .text(base)
            case .stage(2): .text(left)
            default: .text(right)
            }
        }
        session.load()
        let deadline = Date().addingTimeInterval(10)
        while session.state != .ready || session.leftChunks.isEmpty {
            if Date() > deadline { throw TestFailure("session did not load") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return session
    }

    func testBothSidesOfAConflictFollowEachOtherInTheResult() async throws {
        let session = try await loadedSession(base: "a\nb\nc\n", left: "a\nL\nc\n", right: "a\nR\nc\n")
        XCTAssertEqual(session.unresolvedCount, 1)
        let index = try XCTUnwrap(session.conflictIndex(near: 0))
        let both = try XCTUnwrap(session.bothReplacement(forConflictAt: index))
        XCTAssertEqual(both.text, "L\nR\n")
        let resulting = (session.result.string as NSString).replacingCharacters(in: both.range, with: both.text)
        XCTAssertEqual(resulting, "a\nL\nR\nc\n")
    }

    func testANonConflictingChangeHasNoBothReplacement() async throws {
        let session = try await loadedSession(base: "a\nb\nc\nd\ne\n", left: "a\nL\nc\nd\ne\n", right: "a\nb\nc\nd\nR\n")
        XCTAssertEqual(session.unresolvedCount, 0)
        XCTAssertNil(session.conflictIndex(near: 0))
        XCTAssertNil(session.bothReplacement(forConflictAt: 0))
    }

    func testTheNextOpenConflictIsFoundFromTheCaret() async throws {
        let base = "a\nb\nc\nd\ne\nf\ng\n"
        let session = try await loadedSession(
            base: base, left: "a\nL1\nc\nd\ne\nL2\ng\n", right: "a\nR1\nc\nd\ne\nR2\ng\n")
        XCTAssertEqual(session.unresolvedCount, 2)
        let first = try XCTUnwrap(session.conflictIndex(near: 0))
        let second = try XCTUnwrap(session.conflictIndex(near: 3))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(session.bothReplacement(forConflictAt: second)?.text, "L2\nR2\n")
    }
}
