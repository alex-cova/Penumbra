import XCTest
@testable import GitIntelligence

final class GitGraphLayoutTests: XCTestCase {
    private func commit(_ hash: String, _ parents: [String] = []) -> GitCommit {
        GitCommit(hash: hash, parents: parents, author: "a", email: "", date: Date(), refs: [], subject: hash)
    }

    func testLinearHistoryUsesOneLane() {
        var layout = GitGraphLayout()
        let rows = layout.append([commit("c", ["b"]), commit("b", ["a"]), commit("a")])
        XCTAssertEqual(rows.map(\.nodeLane), [0, 0, 0])
        XCTAssertEqual(Set(rows.map(\.colorIndex)).count, 1)
        XCTAssertTrue(rows.allSatisfy { !$0.isMerge })
    }

    func testMergeOpensSecondLaneThenJoins() {
        // m merges (b, f); f and b both descend from a.
        var layout = GitGraphLayout()
        let rows = layout.append([
            commit("m", ["b", "f"]),
            commit("f", ["a"]),
            commit("b", ["a"]),
            commit("a")
        ])
        XCTAssertTrue(rows[0].isMerge)
        XCTAssertEqual(rows[0].nodeLane, 0)
        XCTAssertEqual(rows[1].nodeLane, 1)      // f sits on the branch lane
        XCTAssertEqual(rows[2].nodeLane, 0)      // b stays on the main lane
        // a is reached by both lanes: it lands on lane 0 and lane 1 converges into it.
        XCTAssertEqual(rows[3].nodeLane, 0)
        XCTAssertTrue(rows[3].segments.contains { $0.fromLane == 1 && $0.toLane == 0 && $0.toAnchor == .center })
    }

    func testOctopusMergeUsesThreeLanes() {
        var layout = GitGraphLayout()
        let rows = layout.append([commit("m", ["a", "b", "c"])])
        XCTAssertEqual(rows[0].laneCount, 3)
        XCTAssertEqual(Set(rows[0].segments.map(\.toLane)), [0, 1, 2])
    }

    func testTwoTipsSharingParentConverge() {
        var layout = GitGraphLayout()
        let rows = layout.append([commit("x", ["p"]), commit("y", ["p"]), commit("p")])
        XCTAssertEqual(rows[0].nodeLane, 0)
        XCTAssertEqual(rows[1].nodeLane, 1)
        XCTAssertEqual(rows[2].nodeLane, 0)
    }

    func testFreedSlotIsReused() {
        var layout = GitGraphLayout()
        // Lane 1 opens for "f", closes at its root, then "z" should reuse slot 1 rather than lane 2.
        let rows = layout.append([
            commit("m", ["b", "f"]),
            commit("f"),
            commit("z", ["y"]),
            commit("b")
        ])
        XCTAssertEqual(rows[2].nodeLane, 1)
    }

    func testPagedAppendMatchesSinglePass() {
        let commits = [
            commit("m", ["b", "f"]), commit("f", ["a"]), commit("b", ["a"]), commit("a")
        ]
        var single = GitGraphLayout()
        let expected = single.append(commits)
        var paged = GitGraphLayout()
        let actual = paged.append(Array(commits[..<2])) + paged.append(Array(commits[2...]))
        XCTAssertEqual(actual, expected)
    }
}

final class GitGraphLayoutWorkspaceTests: XCTestCase {
    private func commit(_ hash: String, _ parents: [String] = []) -> GitCommit {
        GitCommit(hash: hash, parents: parents, author: "a", email: "", date: Date(), refs: [], subject: hash)
    }

    func testTheHeadRowIsFlagged() {
        var layout = GitGraphLayout(headHash: "b")
        let rows = layout.append([commit("c", ["b"]), commit("b", ["a"]), commit("a")])
        XCTAssertEqual(rows.map(\.isHead), [false, true, false])
        XCTAssertTrue(rows.allSatisfy { !$0.isWorkingTree })
    }

    func testTheWorkingTreeRowSitsOnTopOfHeadAndJoinsItsLane() {
        var layout = GitGraphLayout(headHash: "b")
        let top = layout.appendWorkingTree(parent: "b")
        let rows = layout.append([commit("c", ["b"]), commit("b", ["a"]), commit("a")])
        XCTAssertTrue(top.isWorkingTree)
        XCTAssertFalse(top.isHead)
        XCTAssertEqual(top.nodeLane, 0)
        // One line from the node down to the lane that waits for HEAD.
        XCTAssertEqual(top.segments.count, 1)
        XCTAssertEqual(top.segments[0].fromAnchor, .center)
        XCTAssertEqual(top.segments[0].toAnchor, .bottom)
        // The other tip, c, gets its own lane: HEAD's lane is held for the working tree.
        XCTAssertEqual(rows[0].nodeLane, 1)
        XCTAssertEqual(rows[1].nodeLane, 0, "b is where the working tree's line arrives")
        XCTAssertTrue(rows[1].isHead)
    }

    func testTheWorkingTreeOfAnUnbornRepositoryHasNoLine() {
        var layout = GitGraphLayout()
        let top = layout.appendWorkingTree(parent: nil)
        XCTAssertTrue(top.isWorkingTree)
        XCTAssertTrue(top.segments.isEmpty)
    }

    func testPagedLayoutMatchesOnePassWithTheWorkingTreeAndHead() {
        // A branchy history: m merges x and y, which both descend from base.
        let history = [
            commit("m", ["x", "y"]), commit("y", ["base"]), commit("x", ["base"]),
            commit("w", ["base"]), commit("base", ["root"]), commit("root")
        ]
        var whole = GitGraphLayout(headHash: "x")
        var wholeRows = [whole.appendWorkingTree(parent: "x")]
        wholeRows += whole.append(history)

        var paged = GitGraphLayout(headHash: "x")
        var pagedRows = [paged.appendWorkingTree(parent: "x")]
        for page in [Array(history[0..<2]), Array(history[2..<5]), Array(history[5...])] {
            pagedRows += paged.append(page)
        }
        XCTAssertEqual(pagedRows, wholeRows)
    }

    func testAnIsolatedRowHasNoLines() {
        let row = GitGraphRow.isolated(isMerge: true)
        XCTAssertTrue(row.segments.isEmpty)
        XCTAssertEqual(row.nodeLane, 0)
        XCTAssertEqual(row.laneCount, 1)
        XCTAssertTrue(row.isMerge)
    }
}

final class GitHistoryPagingTests: XCTestCase {
    func testPagesQuadrupleTheListPerRequest() {
        XCTAssertEqual(GitHistoryPaging.nextPageSize(loaded: 0), 300)
        XCTAssertEqual(GitHistoryPaging.nextPageSize(loaded: 300), 900)
        XCTAssertEqual(300 + GitHistoryPaging.nextPageSize(loaded: 300), 1_200)
        XCTAssertEqual(GitHistoryPaging.nextPageSize(loaded: 1_200), 3_600)
    }

    func testAPageIsBounded() {
        XCTAssertEqual(GitHistoryPaging.nextPageSize(loaded: 1_000_000), GitHistoryPaging.maximumPageSize)
    }

    func testReachingTheEndOfHistoryIsAShortPage() {
        XCTAssertTrue(GitHistoryPaging.isComplete(received: 299, requested: 300))
        XCTAssertFalse(GitHistoryPaging.isComplete(received: 300, requested: 300))
    }

    func testWalkingToTheDeepestCommitTakesAHandfulOfRequests() {
        var loaded = 0
        var requests = 0
        while loaded < 100_000 {
            loaded += GitHistoryPaging.nextPageSize(loaded: loaded)
            requests += 1
        }
        XCTAssertLessThanOrEqual(requests, 10, "fixed 300-commit pages would take 334")
    }
}
