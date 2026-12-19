import GitIntelligence
import XCTest
@testable import Umbra

final class IDEGitRefTreeTests: XCTestCase {
    private func branch(_ name: String, remote: Bool = false, current: Bool = false, upstream: String? = nil) -> GitBranch {
        GitBranch(name: name, kind: remote ? .remote : .local, hash: "h-\(name)", isCurrent: current,
                  upstream: upstream, ahead: current ? 2 : 0, behind: 0, upstreamIsGone: false)
    }

    private func tag(_ name: String) -> GitTag {
        GitTag(name: name, commit: "c-\(name)", isAnnotated: false, subject: "", date: Date(timeIntervalSince1970: 0))
    }

    private func remote(_ name: String) -> GitRemote {
        GitRemote(name: name, fetchURL: "u", pushURL: "u")
    }

    private func titles(_ nodes: [IDEGitRefNode]) -> [String] { nodes.map(\.title) }

    func testSlashSeparatedBranchesFoldIntoFoldersWithFoldersFirst() {
        let tree = IDEGitRefTree.build(
            branches: [branch("main", current: true), branch("feature/login"), branch("feature/ui/button"), branch("fix"), branch("zeta")],
            tags: [], remotes: []
        )
        XCTAssertEqual(titles(tree), ["Local"])
        let local = tree[0].children
        XCTAssertEqual(titles(local), ["feature", "fix", "main", "zeta"], "folders sort before branches")
        XCTAssertEqual(local[0].kind, .folder)
        XCTAssertEqual(titles(local[0].children), ["ui", "login"])
        XCTAssertEqual(local[0].children[0].children.first?.refName, "feature/ui/button")
        XCTAssertEqual(local[2].isCurrent, true)
        XCTAssertEqual(local[2].ahead, 2)
    }

    func testRemotesGroupTheirBranchesAndSkipTheirHeadPointer() {
        let tree = IDEGitRefTree.build(
            branches: [branch("origin/main", remote: true), branch("origin/HEAD", remote: true),
                       branch("origin/dev/x", remote: true), branch("up/main", remote: true)],
            tags: [], remotes: [remote("origin"), remote("up"), remote("empty")]
        )
        let remotes = try! XCTUnwrap(tree.first { $0.id == IDEGitRefTree.remoteID })
        XCTAssertEqual(titles(remotes.children), ["empty", "origin", "up"], "a remote with no branches still shows")
        let origin = remotes.children[1]
        XCTAssertEqual(titles(origin.children), ["dev", "main"])
        XCTAssertEqual(origin.children[1].refName, "origin/main")
        XCTAssertEqual(origin.children[1].tip, "h-origin/main")
        XCTAssertEqual(remotes.refCount, 3, "main, dev/x and up's main; HEAD is not a branch")
    }

    func testTagsFoldAndAnEmptySectionIsLeftOut() {
        let tree = IDEGitRefTree.build(branches: [], tags: [tag("v1"), tag("rel/2.0"), tag("rel/1.0")], remotes: [])
        XCTAssertEqual(titles(tree), ["Tags"])
        XCTAssertEqual(titles(tree[0].children), ["rel", "v1"])
        XCTAssertEqual(titles(tree[0].children[0].children), ["1.0", "2.0"])
        XCTAssertEqual(tree[0].children[1].tip, "c-v1")
    }

    func testAWorktreeMarksItsBranchButNotTheCurrentOne() {
        let tree = IDEGitRefTree.build(
            branches: [branch("main", current: true), branch("topic")], tags: [], remotes: [],
            worktrees: ["topic": "/tmp/topic", "main": "/tmp/main"]
        )
        let local = tree[0].children
        XCTAssertEqual(local.first { $0.title == "topic" }?.worktreePath, "/tmp/topic")
        XCTAssertNil(local.first { $0.title == "main" }?.worktreePath)
    }

    func testFilterKeepsMatchesAndTheirAncestors() {
        let tree = IDEGitRefTree.build(
            branches: [branch("main"), branch("feature/login"), branch("feature/ui/button"), branch("origin/feature/login", remote: true)],
            tags: [tag("v1")], remotes: [remote("origin")]
        )
        let found = IDEGitRefTree.filter(tree, query: "LOGIN")
        XCTAssertEqual(titles(found), ["Local", "Remote"])
        XCTAssertEqual(titles(found[0].children), ["feature"])
        XCTAssertEqual(titles(found[0].children[0].children), ["login"])
        XCTAssertEqual(found.flatMap { $0.children }.count, 2)
        XCTAssertEqual(IDEGitRefTree.filter(tree, query: "  "), tree, "a blank query filters nothing")
        XCTAssertTrue(IDEGitRefTree.filter(tree, query: "zzz").isEmpty)
    }

    func testAFolderThatMatchesKeepsEverythingUnderIt() {
        let tree = IDEGitRefTree.build(branches: [branch("feature/a"), branch("feature/b"), branch("other")], tags: [], remotes: [])
        let found = IDEGitRefTree.filter(tree, query: "feature")
        XCTAssertEqual(titles(found[0].children[0].children), ["a", "b"])
        XCTAssertEqual(found[0].refCount, 2)
    }

    func testFlattenFollowsExpansionAndAQueryOpensEverything() {
        let tree = IDEGitRefTree.build(branches: [branch("main"), branch("feature/a")], tags: [], remotes: [])
        let closed = IDEGitRefTree.flatten(tree, expanded: [])
        XCTAssertEqual(closed.map(\.node.title), ["Local"])
        let local = IDEGitRefTree.flatten(tree, expanded: [IDEGitRefTree.localID])
        XCTAssertEqual(local.map(\.node.title), ["Local", "feature", "main"])
        XCTAssertEqual(local.map(\.depth), [0, 1, 1])
        let all = IDEGitRefTree.flatten(tree, expanded: [], forceOpen: true)
        XCTAssertEqual(all.map(\.node.title), ["Local", "feature", "a", "main"])
    }
}
