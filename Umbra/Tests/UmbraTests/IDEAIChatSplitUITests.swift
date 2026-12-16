import AgentKit
import AppKit
import Penumbra
import SwiftUI
import XCTest

@testable import Umbra

/// The editor beside AI mode's chat, drawn by the real root view in an offscreen window: the chat at full
/// width, a file opened from a link beside it, and the chat at full width again after Collapse. Writes PNGs
/// when `AI_MODE_PNG_DIR` is set, and checks the layout either way.
///
/// Needs a window server, so it runs only with `UMBRA_UI_TESTS=1`:
/// `UMBRA_UI_TESTS=1 swift test --package-path Umbra --filter IDEAIChatSplitUITests`
@MainActor
final class IDEAIChatSplitUITests: XCTestCase, @unchecked Sendable {
    private var directory: URL?
    private var workspace: IDEWorkspace?
    private var window: NSWindow?
    private var keeper: IDEWorkspace?

    override func setUp() async throws {
        try await MainActor.run {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["UMBRA_UI_TESTS"] == "1",
                "set UMBRA_UI_TESTS=1 to run tests that need a window server")
            IDEWorkspace.isSessionPersistenceEnabled = false
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("chat-split-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            self.directory = directory
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("docs"), withIntermediateDirectories: true)
            try (1...40).map { "Line \($0) of the plan." }.joined(separator: "\n")
                .write(to: directory.appendingPathComponent("docs/PLAN.md"), atomically: true, encoding: .utf8)
            let keeper = IDEWorkspace()
            self.keeper = keeper
            IDEWindowRegistry.shared.register(keeper)
            let workspace = IDEWorkspace()
            self.workspace = workspace
            workspace.bootstrap()
            IDEWindowRegistry.shared.register(workspace)
            let window = NSWindow(
                contentRect: NSRect(x: -4_000, y: -4_000, width: 1_200, height: 800),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            self.window = window
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: IDERootView().environment(workspace).frame(minWidth: 960, minHeight: 640))
            window.orderFront(nil)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            if let workspace {
                workspace.windowWillClose()
                window?.contentView = nil
                window?.close()
                workspace.teardown()
                IDEWindowRegistry.shared.unregister(workspace)
            }
            if let keeper { IDEWindowRegistry.shared.unregister(keeper) }
            IDEWorkspace.isSessionPersistenceEnabled = true
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    private func capture(_ name: String) async throws {
        guard let window else {
            return
        }
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(500))
        window.contentView?.layoutSubtreeIfNeeded()
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    func testTheEditorOpensBesideTheChatAndCollapses() async throws {
        let workspace = try XCTUnwrap(self.workspace)
        let directory = try XCTUnwrap(self.directory)
        workspace.showsFirstRunGuide = false
        workspace.openProjectFolder(directory)
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Where is the plan?"))
        chat.handle(.assistantMessage("The plan is in [Plan](docs/PLAN.md#L12). It has forty lines."))
        workspace.mode.showAIMode()
        workspace.mode.showsAIInspector = false
        try await capture("split-1-chat")

        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "docs/PLAN.md", line: 12, column: nil))
        XCTAssertTrue(workspace.mode.showsChatEditor)
        try await capture("split-2-beside")

        workspace.agentEntry.collapseChatEditor()
        XCTAssertFalse(workspace.mode.showsChatEditor)
        try await capture("split-3-collapsed")

        workspace.mode.showEditorBesideChat()
        try await capture("split-4-reopened")
    }

    private func git(_ arguments: String...) throws {
        let directory = try XCTUnwrap(self.directory)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + arguments
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments)")
    }

    /// A file with uncommitted edits shows its change bands when it opens beside the chat, as it does in the editor.
    func testTheEditorBesideTheChatShowsUncommittedChanges() async throws {
        let workspace = try XCTUnwrap(self.workspace)
        let directory = try XCTUnwrap(self.directory)
        try git("init", "-q", "-b", "main")
        try git("add", "-A")
        try git("commit", "-q", "-m", "first")
        try (1...40).map { $0 == 5 ? "Line five, edited." : "Line \($0) of the plan." }.joined(separator: "\n")
            .write(to: directory.appendingPathComponent("docs/PLAN.md"), atomically: true, encoding: .utf8)

        workspace.showsFirstRunGuide = false
        workspace.openProjectFolder(directory)
        workspace.mode.showAIMode()
        try await Task.sleep(for: .seconds(2))
        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "docs/PLAN.md", line: 5, column: nil))
        XCTAssertTrue(workspace.mode.showsChatEditor)

        var changes: [GutterChange] = []
        var stripe = false
        for _ in 0..<50 {
            if let textView = workspace.activeEditor?.textView {
                stripe = textView.showsGutterChangeStripe
                changes = textView.gutterChanges
                if stripe, !changes.isEmpty { break }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(stripe, "the stripe column is on")
        XCTAssertEqual(changes.map(\.line), [5], "line 5 is marked as changed")
        try await capture("split-5-changes")
    }

    /// A file open beside the chat that the agent then edits on disk reloads and shows its change bands.
    func testAnOpenFileEditedOnDiskShowsUncommittedChangesAfterTheReload() async throws {
        let workspace = try XCTUnwrap(self.workspace)
        let directory = try XCTUnwrap(self.directory)
        try git("init", "-q", "-b", "main")
        try git("add", "-A")
        try git("commit", "-q", "-m", "first")

        workspace.showsFirstRunGuide = false
        workspace.openProjectFolder(directory)
        workspace.mode.showAIMode()
        try await Task.sleep(for: .seconds(2))
        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "docs/PLAN.md", line: 5, column: nil))
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(workspace.activeEditor?.textView.gutterChanges.isEmpty ?? false, "clean file: no marks")

        try (1...40).map { $0 == 5 ? "Line five, edited." : "Line \($0) of the plan." }.joined(separator: "\n")
            .write(to: directory.appendingPathComponent("docs/PLAN.md"), atomically: true, encoding: .utf8)

        var changes: [GutterChange] = []
        for _ in 0..<80 {
            changes = workspace.activeEditor?.textView.gutterChanges ?? []
            if !changes.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(workspace.activeEditor?.textView.text.contains("Line five, edited."), true, "the buffer reloaded")
        XCTAssertEqual(changes.map(\.line), [5], "line 5 is marked after the reload")
    }
}
