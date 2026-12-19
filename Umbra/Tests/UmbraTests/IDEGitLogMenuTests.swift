import AppKit
import GitIntelligence
import XCTest
@testable import Umbra

/// The workspace's Log menu and the controller's reveal, over a real repository.
@MainActor
final class IDEGitLogMenuTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        suiteName = "IDEGitLogMenuTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-menu-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runner = SystemGitRunner()
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
        try await IDEGitHistoryStoreTests.buildHistory(1_000, in: directory)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        defaults?.removePersistentDomain(forName: suiteName)
    }

    private func controllerWithHistory() async throws -> IDEGitWorkspaceController {
        let controller = IDEGitWorkspaceController(defaults: defaults)
        let root = directory!
        controller.history.repository = { await GitRepository.discover(from: root) }
        controller.history.reload()
        let deadline = Date().addingTimeInterval(20)
        while controller.history.isLoading || controller.history.revision == 0 {
            if Date() > deadline { XCTFail("history did not load"); break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return controller
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }
    private func item(_ menu: NSMenu, _ title: String) -> NSMenuItem? { menu.items.first { $0.title == title } }

    func testASingleCommitMenuOffersEveryActionAndHeadHasNoCherryPick() async throws {
        let controller = try await controllerWithHistory()
        let rows = controller.history.rows
        let head = rows[0].id
        let menu = try XCTUnwrap(IDEGitLogMenu.menu(ids: [head], clicked: head, controller: controller, gitStatus: IDEGitStatusModel()))
        XCTAssertEqual(item(menu, "Cherry-Pick")?.isEnabled, false, "HEAD cannot be cherry-picked onto itself")
        XCTAssertEqual(item(menu, "Undo Commit")?.isEnabled, true)
        XCTAssertEqual(item(menu, "Squash 1 Commits…")?.isEnabled, false)
        XCTAssertEqual(item(menu, "Go to Parent")?.isEnabled, true)
        XCTAssertEqual(item(menu, "Go to Child")?.isEnabled, false, "HEAD has no child")

        let older = rows[10].id
        let other = try XCTUnwrap(IDEGitLogMenu.menu(ids: [older], clicked: older, controller: controller, gitStatus: IDEGitStatusModel()))
        XCTAssertEqual(item(other, "Cherry-Pick")?.isEnabled, true)
        XCTAssertEqual(item(other, "Undo Commit")?.isEnabled, false)
        XCTAssertEqual(item(other, "Go to Child")?.isEnabled, true)
    }

    func testAMultipleSelectionActsOnAllAndDisablesSingleCommitActions() async throws {
        let controller = try await controllerWithHistory()
        let ids = Set(controller.history.rows[2...4].map(\.id))
        let menu = try XCTUnwrap(IDEGitLogMenu.menu(ids: ids, clicked: controller.history.rows[3].id, controller: controller, gitStatus: IDEGitStatusModel()))
        XCTAssertEqual(item(menu, "Cherry-Pick 3 Commits")?.isEnabled, true)
        XCTAssertEqual(item(menu, "Squash 3 Commits…")?.isEnabled, true)
        XCTAssertEqual(item(menu, "Drop 3 Commits…")?.isEnabled, true)
        XCTAssertEqual(item(menu, "Checkout Revision")?.isEnabled, false)
        XCTAssertEqual(item(menu, "Edit Commit Message…")?.isEnabled, false)
        XCTAssertEqual(item(menu, "Open on Web")?.isEnabled, false)
    }

    func testCopyRevisionPutsTheSelectionOldestFirst() async throws {
        let controller = try await controllerWithHistory()
        let rows = controller.history.rows
        let ids = Set([rows[1].id, rows[2].id, rows[3].id])
        let menu = try XCTUnwrap(IDEGitLogMenu.menu(ids: ids, clicked: rows[2].id, controller: controller, gitStatus: IDEGitStatusModel()))
        let copy = try XCTUnwrap(item(menu, "Copy Revision"))
        NSPasteboard.general.clearContents()
        _ = copy.target?.perform(copy.action, with: copy)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), [rows[3].id, rows[2].id, rows[1].id].joined(separator: "\n"))
    }

    func testTheWorkingTreeRowHasNoMenu() async throws {
        let controller = try await controllerWithHistory()
        controller.history.setWorkingTreeChanges(2)
        let deadline = Date().addingTimeInterval(10)
        while controller.history.rows.first?.isWorkingTree != true, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(IDEGitLogMenu.menu(
            ids: [GitGraphLayout.workingTreeHash], clicked: GitGraphLayout.workingTreeHash,
            controller: controller, gitStatus: IDEGitStatusModel()
        ))
    }

    func testRevealPagesToADeepCommitSelectsAndScrollsToIt() async throws {
        let controller = try await controllerWithHistory()
        XCTAssertEqual(controller.history.rows.count, 300)
        let discovered = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(discovered)
        let oldest = try await repo.log(scope: .all, skip: 999, limit: 1).first!.hash

        controller.reveal(oldest)
        let deadline = Date().addingTimeInterval(20)
        while controller.scrollRequest == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(controller.selectedCommitHash, oldest)
        XCTAssertEqual(controller.selectedCommitHashes, [oldest])
        XCTAssertEqual(controller.scrollRequest?.id, oldest)
        XCTAssertEqual(controller.history.index(of: oldest), 999)
    }

    func testAReloadKeepsTheSelectedCommitLoaded() async throws {
        let controller = try await controllerWithHistory()
        let discovered = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(discovered)
        let deep = try await repo.log(scope: .all, skip: 700, limit: 1).first!.hash
        controller.reveal(deep)
        let deadline = Date().addingTimeInterval(20)
        while controller.history.index(of: deep) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }

        controller.history.reload()
        let reloaded = Date().addingTimeInterval(20)
        while controller.history.index(of: deep) == nil, Date() < reloaded { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(controller.history.index(of: deep), 700, "the selected commit is paged back in after a ref change")
    }
}
