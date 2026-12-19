import XCTest
@testable import GitIntelligence

final class GitRebaseOutcomeTests: XCTestCase {
    private func step(_ action: GitRebaseStep.Action, _ name: String, message: String? = nil) -> GitRebaseStep {
        GitRebaseStep(action: action, hash: name + "000000", subject: "subject " + name, message: message)
    }

    func testAnUntouchedPlanLeavesEveryCommit() {
        let outcome = GitRebasePlan(steps: [step(.pick, "a"), step(.pick, "b")]).outcome()
        XCTAssertEqual(outcome.commits.map(\.subject), ["subject a", "subject b"])
        XCTAssertTrue(outcome.dropped.isEmpty)
        XCTAssertTrue(outcome.commits.allSatisfy { !$0.isCombined && !$0.isReworded && !$0.pausesForEdit })
    }

    func testDroppedCommitsLeaveTheHistoryAndAreListed() {
        let outcome = GitRebasePlan(steps: [step(.pick, "a"), step(.drop, "b"), step(.pick, "c")]).outcome()
        XCTAssertEqual(outcome.commits.map(\.subject), ["subject a", "subject c"])
        XCTAssertEqual(outcome.dropped.map(\.subject), ["subject b"])
    }

    func testSquashAndFixupMeldIntoTheCommitAbove() {
        let outcome = GitRebasePlan(steps: [step(.pick, "a"), step(.squash, "b"), step(.fixup, "c"), step(.pick, "d")]).outcome()
        XCTAssertEqual(outcome.commits.count, 2)
        XCTAssertEqual(outcome.commits[0].sources, ["a000000", "b000000", "c000000"])
        XCTAssertTrue(outcome.commits[0].isCombined)
        XCTAssertEqual(outcome.commits[0].subject, "subject a")
        XCTAssertEqual(outcome.commits[1].sources, ["d000000"])
    }

    func testAGroupsFinalMessageNamesTheCombinedCommit() {
        let plan = GitRebasePlan(steps: [step(.pick, "a", message: "Combined work\n\nlong body"), step(.squash, "b")])
        XCTAssertEqual(plan.outcome().commits.map(\.subject), ["Combined work"])
    }

    func testRewordAndEditAreMarked() {
        let outcome = GitRebasePlan(steps: [step(.reword, "a", message: "Better words"), step(.edit, "b")]).outcome()
        XCTAssertEqual(outcome.commits[0].subject, "Better words")
        XCTAssertTrue(outcome.commits[0].isReworded)
        XCTAssertTrue(outcome.commits[1].pausesForEdit)
    }

    func testDroppingTheHeadOfAGroupMeldsTheNextIntoNothingAbove() {
        // The plan is invalid (validation refuses it), but showing it must not crash.
        let outcome = GitRebasePlan(steps: [step(.drop, "a"), step(.squash, "b")]).outcome()
        XCTAssertEqual(outcome.commits.count, 1)
        XCTAssertEqual(outcome.dropped.count, 1)
    }
}
