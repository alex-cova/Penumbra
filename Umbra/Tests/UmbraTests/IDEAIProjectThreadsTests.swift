import AgentKit
import AppKit
import Foundation
@testable import Umbra
import XCTest

@MainActor
final class IDEAIProjectThreadsTests: XCTestCase, @unchecked Sendable {
    private var base: URL!
    private var viewer: IDEWorkspace!
    private var owner: IDEWorkspace!
    private var registry: IDEAIProjectThreads!

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            registry = IDEAIProjectThreads()
            viewer = IDEWorkspace()
            owner = IDEWorkspace()
            for (index, workspace) in [viewer!, owner!].enumerated() {
                let root = base.appendingPathComponent("\(index)/Project", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                workspace.project.setRoot(root)
                registry.register(workspace)
            }
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            registry.shutdown()
            viewer.teardown()
            owner.teardown()
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: base)
        }
    }

    func testUnsavedRemoteRunIsSearchableAndSelectingItPreservesEditorAndDraft() throws {
        let chat = owner.agent.selected
        chat.customTitle = "Review parser"
        chat.setRunningForTesting(true)
        defer { chat.setRunningForTesting(false) }
        let root = try XCTUnwrap(owner.projectRootURL?.path)
        let localRoot = viewer.projectRootURL
        viewer.agent.draft = "local draft"
        owner.agent.addConversation()
        let result = registry.groups(in: viewer, query: "parser")
        XCTAssertEqual(result.map(\.projectRoot), [root])
        XCTAssertEqual(result.first?.rows.map(\.id), [chat.conversationID])
        let address = try XCTUnwrap(registry.address(root: root, session: chat.conversationID, excluding: viewer.agent))
        registry.present(address, in: viewer)
        XCTAssertEqual(viewer.aiMode.presentedThread, address)
        XCTAssertEqual(owner.agent.selectedID, chat.id)
        XCTAssertEqual(viewer.agent.draft, "local draft")
        XCTAssertEqual(viewer.projectRootURL, localRoot)
        XCTAssertEqual(owner.agent.activeThreadCount, 1)
        XCTAssertEqual(viewer.agent.activeThreadCount, 0)
        registry.unregister(owner)
        XCTAssertNil(registry.resolve(address))
        XCTAssertTrue(registry.groups(in: viewer, query: "parser").isEmpty)
    }

    func testRemoteNewThreadAndStaleAddressCannotFollowResetOrReplacement() throws {
        let root = try XCTUnwrap(owner.projectRootURL?.path)
        let original = owner.agent.selected
        original.draft = "keep"
        XCTAssertTrue(registry.start(in: root, from: viewer))
        let address = try XCTUnwrap(viewer.aiMode.presentedThread)
        XCTAssertEqual(original.draft, "keep")
        XCTAssertEqual(registry.resolve(address)?.chat.effectiveRoot?.path, root)
        owner.agent.clear()
        XCTAssertNil(registry.resolve(address))
        XCTAssertTrue(registry.start(in: root, from: viewer))
        let newer = try XCTUnwrap(viewer.aiMode.presentedThread)
        owner.agent.detachProjectThreads()
        XCTAssertNil(registry.resolve(newer))
        XCTAssertEqual(owner.agent.conversations.count, 1)
        XCTAssertTrue(owner.agent.selected.isEmpty)
    }

    func testOwnersShareClaimsAndClosingOneOnlyReleasesItsOwnFiles() throws {
        let a = viewer.agent.selected
        let b = owner.agent.selected
        XCTAssertTrue(viewer.agent.fileClaims === owner.agent.fileClaims)
        let path = try XCTUnwrap(owner.projectRootURL).appendingPathComponent("a.txt").path
        let other = try XCTUnwrap(viewer.projectRootURL).appendingPathComponent("a.txt").path
        XCTAssertNil(owner.agent.fileClaims.claim([path], for: b.id, title: "B"))
        XCTAssertEqual(viewer.agent.fileClaims.claim([path], for: a.id, title: "A")?.tab, b.id)
        XCTAssertNil(viewer.agent.fileClaims.claim([other], for: a.id, title: "A"))
        owner.agent.detachProjectThreads()
        XCTAssertNil(viewer.agent.fileClaims.holder(of: path))
        XCTAssertEqual(viewer.agent.fileClaims.holder(of: other)?.tab, a.id)
    }

    func testWindowCloseCanCancelStopOrKeepTheProjectUntilReopened() async throws {
        let root = try XCTUnwrap(owner.projectRootURL)
        let context = owner.agentContext
        let shared = IDEAIProjectThreads.shared
        defer { shared.closeBackground(context) }
        context.agent.selected.setRunningForTesting(true)
        defer { context.agent.selected.setRunningForTesting(false) }
        owner.alertPresenter = ScriptedAlertPresenter([.button(2), .button(1), .button(0)])
        let cancelled = await owner.confirmCloseWindow()
        XCTAssertFalse(cancelled)
        XCTAssertFalse(context.keepsRunningOnWindowClose)
        let stopping = await owner.confirmCloseWindow()
        XCTAssertTrue(stopping)
        XCTAssertFalse(context.keepsRunningOnWindowClose)
        let keeping = await owner.confirmCloseWindow()
        XCTAssertTrue(keeping)
        XCTAssertTrue(context.keepsRunningOnWindowClose)
        owner.windowWillClose()
        XCTAssertTrue(shared.backgroundProject(at: root) === context)
        XCTAssertNil(context.bridge.workspace)
        XCTAssertTrue(context.agent.selected.isRunning)

        let next = IDEWorkspace()
        defer { next.teardown() }
        next.applyProjectRoot(root)
        XCTAssertNil(shared.backgroundProject(at: root))
        XCTAssertTrue(next.agentContext === context)
        XCTAssertFalse(context.keepsRunningOnWindowClose, "a window that takes the context does not inherit the old answer")
        XCTAssertTrue(next.agent.selected.isRunning)
        XCTAssertTrue(context.bridge.workspace === next)
    }

    func testPresentingFromAShownProjectGoesToItsWindowInsteadOfReplacingItsChat() throws {
        let root = try XCTUnwrap(owner.projectRootURL?.path)
        let first = owner.agent.selected
        let second = owner.agent.addConversation()
        owner.agent.select(first.id)
        owner.agent.isShownInAIMode = true
        XCTAssertTrue(registry.isShownToItsUser(owner.agentContext))

        // The chat its user is looking at can be viewed in place; nothing changes for them.
        let same = try XCTUnwrap(registry.address(root: root, session: first.conversationID, excluding: viewer.agent))
        registry.present(same, in: viewer)
        XCTAssertEqual(viewer.aiMode.presentedThread, same)
        XCTAssertEqual(owner.agent.selectedID, first.id)

        // Another chat is not taken from under them: the viewer is sent to their window.
        viewer.aiMode.presentedThread = nil
        let other = try XCTUnwrap(registry.address(root: root, session: second.conversationID, excluding: viewer.agent))
        registry.present(other, in: viewer)
        XCTAssertNil(viewer.aiMode.presentedThread)

        // A project nobody is looking at can be selected into from outside.
        owner.agent.isShownInAIMode = false
        owner.agent.select(first.id)
        XCTAssertFalse(registry.isShownToItsUser(owner.agentContext))
        registry.present(other, in: viewer)
        XCTAssertEqual(viewer.aiMode.presentedThread, other)
        XCTAssertEqual(owner.agent.selectedID, second.id)
    }

    func testBackgroundNotificationOpensItsThreadAndIsQuietWhileItIsShown() async throws {
        let folder = base.appendingPathComponent("Background", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared  // `activeWorkspace` reads `NSApp.keyWindow`
        IDEWindowRegistry.shared.register(viewer)
        defer { IDEWindowRegistry.shared.unregister(viewer) }
        registry.open(folder, from: viewer)
        let address = try XCTUnwrap(viewer.aiMode.presentedThread)
        let context = try XCTUnwrap(registry.resolve(address)?.owner)
        let chat = try XCTUnwrap(registry.resolve(address)?.chat)

        let target = try XCTUnwrap(IDEWindowRegistry.shared.activeWorkspace)
        context.agent.onNotify?(chat.id, "“Review” needs you", "approval", .warning)
        let posted = try XCTUnwrap(target.notifications.items.first)
        XCTAssertEqual(posted.action, .showProjectThread(address))
        XCTAssertEqual(posted.category, .agent)

        // Not in view until a key window shows it; then the thread's own user is looking at it.
        XCTAssertFalse(context.agent.isInView(chat))
        XCTAssertFalse(registry.isPresented(context: context.id, tab: chat.id))
        context.agent.isPresentedElsewhere = { $0 == chat.id }
        XCTAssertTrue(context.agent.isInView(chat))
    }

    func testThePresentationHostFollowsTheContextAndNotJustItsRoot() throws {
        let folder = base.appendingPathComponent("Background", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(IDEAIModeView.hostKey(for: nil))

        registry.open(folder, from: viewer)
        let first = try XCTUnwrap(registry.backgroundProject(at: folder))
        let firstKey = try XCTUnwrap(IDEAIModeView.hostKey(for: first))
        registry.closeBackground(first)

        // The same folder opened again is a new context at the same root: the host must be rebuilt.
        registry.open(folder, from: viewer)
        let second = try XCTUnwrap(registry.backgroundProject(at: folder))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.backgroundRoot?.path, folder.resolvingSymlinksInPath().path)
        let secondKey = try XCTUnwrap(IDEAIModeView.hostKey(for: second))
        XCTAssertNotEqual(secondKey, firstKey)

        // And a context that moves into a window keeps its id but must still retire the host.
        second.attach(to: owner)
        XCTAssertNotEqual(IDEAIModeView.hostKey(for: second), secondKey)
    }

    func testBackgroundRunsWithoutAWindowAndReusesCanonicalFolder() async throws {
        let folder = base.appendingPathComponent("Background", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let local = viewer.agent.selected
        local.draft = "local"
        registry.open(alias, from: viewer)
        let address = try XCTUnwrap(viewer.aiMode.presentedThread)
        let context = try XCTUnwrap(registry.resolve(address)?.owner)
        XCTAssertNil(context.bridge.workspace)
        XCTAssertNil(context.bridge.agentBrowserTab)
        XCTAssertEqual(context.agent.projectRoot?.path, folder.resolvingSymlinksInPath().path)
        try await context.bridge.agentCreateFile(relativePath: "A.txt", contents: "first")
        let saved = folder.appendingPathComponent("A.txt")
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "first")
        do {
            try await context.bridge.agentCreateFile(relativePath: "../escape.txt", contents: "outside")
            XCTFail("a background edit must stay under the root")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("escape.txt").path))
        registry.open(folder, from: viewer)
        XCTAssertEqual(registry.background.count, 1)
        XCTAssertNotEqual(viewer.aiMode.presentedThread?.tab, address.tab)
        XCTAssertEqual(viewer.agent.draft, "local")
        registry.closeBackground(context)
        XCTAssertNil(registry.resolve(address))
        XCTAssertNil(context.agent.host)
        XCTAssertNil(context.bridge.agentProjectRoot)
    }

    func testPendingApprovalAndLiveBridgeSurviveWindowCloseAndReattach() async throws {
        let root = try XCTUnwrap(owner.projectRootURL)
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.test.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        owner.installAgentContext(IDEAgentProjectContext(settings: settings))
        let context = owner.agentContext
        let chat = context.agent.selected
        let client = MockLLMClient(turns: [
            .toolCalls((id: "ask", name: "run_command", arguments: #"{"command":"echo hello"}"#)),
            .text("finished in background"),
        ])
        context.agent.settings.acceptDisclosure(for: .anthropic)
        context.agent.choiceClientFactory = { _, _ in client }
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5")
        chat.submit(text: "request approval")
        for _ in 0..<500 where !chat.isAwaitingUser { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(chat.isAwaitingUser)
        let address = try XCTUnwrap(registry.address(root: root.path, session: chat.conversationID, excluding: viewer.agent))
        let receipt = chat.receiptID
        let box = IDEAgentHostBox(context.bridge)
        XCTAssertTrue(registry.detach(owner))
        registry.unregister(owner)
        owner.teardown()
        XCTAssertNil(context.bridge.workspace)
        XCTAssertTrue(registry.resolve(address)?.chat === chat)
        XCTAssertEqual(chat.receiptID, receipt)
        XCTAssertTrue(chat.isAwaitingUser)
        try await box.createFile(relativePath: "after.txt", contents: "after")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("after.txt"), encoding: .utf8), "after")
        chat.decide(callID: "ask", .deny(note: nil))
        for _ in 0..<500 where chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(chat.entries.contains { $0.text == "finished in background" })

        let reopened = IDEWorkspace()
        defer { reopened.teardown() }
        reopened.project.setRoot(root)
        registry.register(reopened)
        registry.reattach(reopened, root: root)
        XCTAssertTrue(registry.background.isEmpty)
        XCTAssertTrue(reopened.agent.selected === chat)
        XCTAssertTrue(context.bridge.workspace === reopened)
        XCTAssertTrue(registry.resolve(address)?.chat === chat)
        XCTAssertEqual(client.requests.count, 2)
    }
}
