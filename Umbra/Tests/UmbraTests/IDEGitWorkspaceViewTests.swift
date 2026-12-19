import AppKit
import GitIntelligence
import SwiftUI
import XCTest
@testable import Umbra

/// The whole workspace view in a window over a real repository: it builds, shows the history, follows the
/// selection into the inspector and survives every destination. `GIT_WORKSPACE_PNG_DIR=/path` writes pictures.
@MainActor
final class IDEGitWorkspaceViewTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var window: NSWindow?
    private var workspace: IDEWorkspace?
    private var hadFlag: Any?

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
        IDEWorkspace.isSessionPersistenceEnabled = false
        hadFlag = UserDefaults.standard.object(forKey: IDEGitPreferences.workspaceEnabledKey)
        UserDefaults.standard.set(true, forKey: IDEGitPreferences.workspaceEnabledKey)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-view-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runner = SystemGitRunner()
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
        try await IDEGitHistoryStoreTests.buildHistory(60, in: directory, author: { $0 % 7 == 0 ? "Grace Hopper" : "Ada Lovelace" })
        _ = try await runner.run(["tag", "v1.0", "HEAD~10"], in: directory)
        _ = try await runner.run(["branch", "feature/login", "HEAD~20"], in: directory)
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        window = nil
        workspace = nil
        if let hadFlag { UserDefaults.standard.set(hadFlag, forKey: IDEGitPreferences.workspaceEnabledKey) }
        else { UserDefaults.standard.removeObject(forKey: IDEGitPreferences.workspaceEnabledKey) }
        IDEWorkspace.isSessionPersistenceEnabled = true
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func findTable(in view: NSView) -> IDEGitTableView? {
        if let table = view as? IDEGitTableView { return table }
        for sub in view.subviews { if let found = findTable(in: sub) { return found } }
        return nil
    }

    private func mount() async throws -> (IDEWorkspace, NSHostingView<AnyView>) {
        let workspace = IDEWorkspace()
        workspace.bootstrap()
        workspace.showsFirstRunGuide = false
        workspace.openProjectFolder(directory)
        self.workspace = workspace
        try await waitUntil("the repository") { workspace.gitStatus.isRepository && !workspace.gitStatus.branchInfos.isEmpty }
        workspace.gitWorkspace.show()
        XCTAssertTrue(workspace.mode.isGitMode)

        let host = NSHostingView(rootView: AnyView(
            IDEGitWorkspaceView().environment(workspace).frame(width: 1_400, height: 800)
                .background(IDEAppearance.ColorToken.window)
        ))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_400, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4_000, y: -4_000))
        window.orderFront(nil)
        self.window = window
        return (workspace, host)
    }

    private func capture(_ name: String, settle: UInt64 = 400_000_000) async throws {
        guard let directory = ProcessInfo.processInfo.environment["GIT_WORKSPACE_PNG_DIR"],
              let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        try await Task.sleep(nanoseconds: settle)
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    func testTheWorkspaceShowsTheHistoryAndTheInspectorFollowsTheSelection() async throws {
        let (workspace, host) = try await mount()
        var table: IDEGitTableView?
        try await waitUntil("the commit table with its rows") {
            table = self.findTable(in: host)
            return (table?.numberOfRows ?? 0) == 60
        }
        let controller = workspace.gitWorkspace
        try await waitUntil("the total count") { controller.history.totalCommitCount == 60 }
        try await capture("1-history")

        let id = try XCTUnwrap(controller.history.rows[4].id)
        table?.selectRowIndexes([4], byExtendingSelection: false)
        XCTAssertEqual(controller.selectedCommitHash, id)
        try await waitUntil("the inspector's commit") {
            if case .commit(let details) = controller.inspector.content { details.commit.hash == id } else { false }
        }
        controller.inspector.selectedFile = "f.txt"
        try await capture("2-inspector-diff", settle: 2_000_000_000)
        controller.inspector.selectedFile = nil

        table?.selectRowIndexes([4, 9], byExtendingSelection: false)
        try await waitUntil("the comparison") { if case .comparison = controller.inspector.content { true } else { false } }
        try await capture("3-compare")
    }

    func testTheChangesDestinationStagesAndCommitsFromTheComposer() async throws {
        let runner = SystemGitRunner()
        try "one\ntwo\nthree\nfour\n".write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "notes.txt"], in: directory)
        _ = try await runner.run(["commit", "-qm", "notes"], in: directory)
        try "one\nTWO\nTHREE\nfour\n".write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try "fresh\n".write(to: directory.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        let (workspace, _) = try await mount()
        let status = workspace.gitStatus
        let controller = workspace.gitWorkspace
        try await waitUntil("both changes") { status.changes.count == 2 }
        try await waitUntil("the saved layout") { controller.layoutLoadCount > 0 }
        controller.destination = .changes
        XCTAssertEqual(controller.destination, .changes)
        try await Task.sleep(nanoseconds: 500_000_000)
        try await capture("5-changes-empty-staged")

        let notes = try XCTUnwrap(status.changes.first { $0.relativePath == "notes.txt" })
        status.selectChange(row: IDEGitListedChange(section: .unstaged, path: notes.path))
        try await capture("6-changes-diff", settle: 1_500_000_000)

        // Moving a file between sections is what a drop does: the rules decide, the model stages.
        let drag = IDEGitChangeDrag.shared
        let fresh = try XCTUnwrap(status.changes.first { $0.relativePath == "new.txt" })
        drag.begin(from: .unstaged, paths: [fresh.path])
        let targets = drag.targets(dropped: [fresh.path], onto: .staged, changes: status.changes)
        drag.end()
        XCTAssertEqual(targets, [fresh.path])
        status.stage(paths: targets)
        try await waitUntil("the file staged") { status.changes.first { $0.relativePath == "new.txt" }?.staged != nil }

        // The composer's message is `subject`, a blank line and the description.
        status.commitMessage = IDEGitCommitMessageParts(subject: "Add new.txt", body: "Fresh file.").message
        try await capture("7-changes-staged", settle: 600_000_000)
        status.commit()
        try await waitUntil("the commit") { status.commitMessage.isEmpty && status.changes.count == 1 }
        let message = try await runner.run(["log", "-1", "--format=%B"], in: directory).text
        XCTAssertEqual(message.trimmingCharacters(in: .whitespacesAndNewlines), "Add new.txt\n\nFresh file.")
        XCTAssertNil(IDEGitCommitDrafts().draft(for: directory.path), "a committed message is no longer a draft")
        try await capture("8-after-commit")
    }

    func testTheUndoHistoryListsAResetAndTheReflog() async throws {
        let (workspace, host) = try await mount()
        let status = workspace.gitStatus
        let controller = workspace.gitWorkspace
        try await waitUntil("the history") { self.findTable(in: host)?.numberOfRows == 60 }
        try await waitUntil("the saved layout") { controller.layoutLoadCount > 0 }
        let runner = SystemGitRunner()
        let earlier = try await runner.run(["rev-parse", "HEAD~3"], in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
        status.reset(to: earlier, mode: .hard)
        try await waitUntil("the journal entry") { status.operationJournal.first?.title == "Reset" }
        controller.destination = .undoHistory
        try await waitUntil("the assessment") { status.operationJournal.first.flatMap { status.undoAssessments[$0.id] } != nil }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(status.undoAssessments[status.operationJournal[0].id]?.isAvailable, true)
        try await capture("9-undo-operations")
        try await waitUntil("the reflog") { !status.reflogEntries.isEmpty }
        XCTAssertTrue(status.reflogEntries.contains { $0.message.hasPrefix("reset") }, "\(status.reflogEntries.map(\.message))")
    }

    func testEveryDestinationRenders() async throws {
        let (workspace, host) = try await mount()
        let controller = workspace.gitWorkspace
        try await waitUntil("the history") { self.findTable(in: host)?.numberOfRows == 60 }
        for destination in IDEGitWorkspaceDestination.allCases {
            controller.destination = destination
            try await Task.sleep(nanoseconds: 300_000_000)
            try await capture("dest-\(destination.rawValue)")
        }
        controller.destination = .history
        controller.showsSidebar = false
        controller.showsInspector = false
        try await Task.sleep(nanoseconds: 300_000_000)
        try await capture("panes-hidden")
        XCTAssertNotNil(findTable(in: host), "the table survives hiding both side panes")
    }

    func testTheSidebarListsBranchesAndTagsAndRevealsOnDemand() async throws {
        let (workspace, host) = try await mount()
        let controller = workspace.gitWorkspace
        try await waitUntil("the history") { self.findTable(in: host)?.numberOfRows == 60 }
        let status = workspace.gitStatus
        try await waitUntil("the tags") { !status.tags.isEmpty }
        let tree = IDEGitRefTree.build(branches: status.branchInfos, tags: status.tags, remotes: status.remoteInfos)
        let flat = IDEGitRefTree.flatten(tree, expanded: [], forceOpen: true).map(\.node.title)
        XCTAssertTrue(flat.contains("main"))
        XCTAssertTrue(flat.contains("feature"))
        XCTAssertTrue(flat.contains("login"))
        XCTAssertTrue(flat.contains("v1.0"))

        let tag = try XCTUnwrap(status.tags.first { $0.name == "v1.0" })
        controller.reveal(tag.commit)
        try await waitUntil("the tag's commit to be selected") { controller.selectedCommitHash == tag.commit }
        XCTAssertEqual(controller.scrollRequest?.id, tag.commit)
        try await capture("4-revealed-tag")
    }
}
