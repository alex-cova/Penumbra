// swiftlint:disable type_body_length
import Foundation
@testable import Umbra
import XCTest

/// AI mode is a window mode: it covers the editor, is saved with the window, and leaves the
/// editor's own state alone.
@MainActor
final class IDEAIModeTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
        super.tearDown()
    }

    /// Going back to the editor focuses a text view, which needs the adapter `bootstrap()` wires (the window runs it when it appears).
    private func makeWorkspace() -> IDEWorkspace {
        let workspace = IDEWorkspace()
        workspace.bootstrap()
        return workspace
    }

    func testAWindowStartsInTheEditorAndTheModeToggles() {
        let workspace = makeWorkspace()
        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertFalse(workspace.mode.isAIMode)

        workspace.mode.toggleAIMode()
        XCTAssertTrue(workspace.mode.isAIMode)
        workspace.mode.toggleAIMode()
        XCTAssertEqual(workspace.mode.current, .editor)
    }

    func testShowingAIModeOpensTheRequestedTabAndKeepsItWhenGoingBackAndForth() {
        let workspace = makeWorkspace()
        workspace.mode.showAIMode(tab: .chat)
        XCTAssertEqual(workspace.mode.aiTab, .chat)
        workspace.mode.showEditorMode()
        workspace.mode.showAIMode()
        XCTAssertEqual(workspace.mode.aiTab, .chat, "no tab asked for: it comes back where it was")

        // Asking for a tab while already in AI mode switches it.
        workspace.mode.showAIMode(tab: .code)
        XCTAssertEqual(workspace.mode.aiTab, .code)
        XCTAssertTrue(workspace.mode.isAIMode)
    }

    func testOpeningSettingsKeepsAIMode() {
        let workspace = makeWorkspace()
        workspace.mode.showAIMode()
        workspace.showSettings()
        XCTAssertTrue(workspace.mode.isAIMode)
        IDESettingsPresentation.shared.clearContext()
    }

    func testLeavingAIModeForTheEditorNeedsNoFocusAndOnlyActsInAIMode() {
        let workspace = makeWorkspace()
        workspace.mode.leaveAIModeForEditor()
        XCTAssertEqual(workspace.mode.current, .editor)
        workspace.mode.showAIMode()
        workspace.mode.leaveAIModeForEditor()
        XCTAssertEqual(workspace.mode.current, .editor)
    }

    func testTheModeAndTabAreSavedWithTheWindow() throws {
        let workspace = makeWorkspace()
        workspace.mode.showAIMode(tab: .chat)
        let session = workspace.makeSession()
        XCTAssertEqual(session.windowMode, .ai)
        XCTAssertEqual(session.aiTab, .chat)

        let decoded = try JSONDecoder().decode(IDEWindowSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded.windowMode, .ai)
        XCTAssertEqual(decoded.aiTab, .chat)
    }

    func testASessionFromBeforeAIModeOpensInTheEditorAndASurvivingModeIsNotForgottenWithTheFolder() throws {
        let old = try JSONDecoder().decode(IDEWindowSession.self, from: Data(#"{"sidebarWidth":250}"#.utf8))
        XCTAssertNil(old.windowMode)
        XCTAssertNil(old.aiTab)

        // A value this build does not know decodes as none, not as a failure that loses the window.
        let future = try JSONDecoder().decode(
            IDEWindowSession.self, from: Data(#"{"sidebarWidth":250,"windowMode":"hologram","aiTab":"voice"}"#.utf8))
        XCTAssertNil(future.windowMode)
        XCTAssertEqual(future.sidebarWidth, 250)

        let closed = IDEWindowSession(windowMode: .ai, aiTab: .chat).closingFolder(homeDirectory: URL(fileURLWithPath: "/tmp"))
        XCTAssertEqual(closed.windowMode, .ai, "Chat needs no folder, so closing one does not leave AI mode")
        XCTAssertEqual(closed.aiTab, .chat)
    }

    func testTheModePaletteCommandsAreRegisteredAndWork() {
        let workspace = makeWorkspace()
        let registry = workspace.palette.current!.commandRegistry
        XCTAssertEqual(registry.command(id: "app.toggleAIMode")?.title, "Toggle AI Mode")

        registry.command(id: "app.aiChat")?.action()
        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertEqual(workspace.mode.aiTab, .chat)
        registry.command(id: "app.aiCode")?.action()
        XCTAssertEqual(workspace.mode.aiTab, .code)
        registry.command(id: "app.toggleAIMode")?.action()
        XCTAssertEqual(workspace.mode.current, .editor)
    }

    func testAFolderOpenedForAIModeLandsInAIModeOnTheCodeTab() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ai-open-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let workspace = makeWorkspace()
        workspace.mode.aiTab = .chat
        workspace.aiMode.pendingOpen = IDEAIOpenRequest()
        workspace.openProjectFolder(folder)
        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertEqual(workspace.mode.aiTab, .code)
        XCTAssertNil(workspace.aiMode.pendingOpen, "the request is used once")
        XCTAssertEqual(workspace.project.rootURL?.standardizedFileURL, folder.standardizedFileURL)
        workspace.teardown()
    }

    func testAFolderOpenedTheOrdinaryWayStaysInTheEditor() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-open-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let workspace = makeWorkspace()
        workspace.openProjectFolder(folder)
        XCTAssertEqual(workspace.mode.current, .editor)
        workspace.teardown()
    }

    func testAProjectThatIsAlreadyOpenIsShownInAIModeWithoutGoingThroughTheRegistry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("same-open-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let workspace = makeWorkspace()
        workspace.openProjectFolder(folder)
        workspace.aiMode.openProject(folder)
        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertEqual(workspace.mode.aiTab, .code)
        workspace.teardown()
    }

    func testOpeningAFileFromTheAgentKeepsChatBesideEditor() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("show-open-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "hello".write(to: folder.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: folder) }

        let workspace = makeWorkspace()
        workspace.openProjectFolder(folder)
        workspace.mode.showAIMode()
        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "A.txt", line: nil, column: nil))
        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertTrue(workspace.mode.showsChatEditor)
        workspace.mode.showsChatEditor = false
        XCTAssertEqual(workspace.activeSelectedDocument?.url?.lastPathComponent, "A.txt")
        XCTAssertEqual(workspace.mode.current, .ai)
        workspace.teardown()
    }

    /// The editor beside the chat: following a link opens it and stays in AI mode, a second link to an open file
    /// focuses its tab, collapsing keeps the tabs, the unsaved edit, the split's width and the draft, and closing
    /// the last tab gives the chat the whole width again.
    func testTheEditorBesideTheChatKeepsItsStateAndGoesWhenTheLastTabCloses() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("split-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["A.txt", "B.txt"] { try "hello \(name)".write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        defer { try? FileManager.default.removeItem(at: folder) }

        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(folder)
        workspace.mode.showAIMode()
        workspace.agent.draft = "a half-written follow-up"
        let reference = { IDEAgentFileLinks.Reference(path: $0, line: nil, column: nil) }

        await workspace.agentEntry.openCitedFile(reference("A.txt"))
        XCTAssertEqual(workspace.mode.current, .ai, "following a link does not leave AI mode")
        XCTAssertTrue(workspace.mode.showsChatEditor)
        await workspace.agentEntry.openCitedFile(reference("B.txt"))
        await workspace.agentEntry.openCitedFile(reference("A.txt"))
        let pane = workspace.workbench.activePane
        XCTAssertEqual(pane.documents.count, 2, "a second link to an open file focuses its tab")
        XCTAssertEqual(pane.selectedDocument?.url?.lastPathComponent, "A.txt")

        workspace.mode.aiChatSplitWidth = 520
        let edited = "hello A.txt, edited"
        workspace.host(for: workspace.workbench.activePaneID).textView.text = edited
        let focusRequests = workspace.agent.composerFocusRequest

        workspace.agentEntry.collapseChatEditor()
        XCTAssertFalse(workspace.mode.showsChatEditor)
        XCTAssertEqual(workspace.agent.composerFocusRequest, focusRequests + 1, "the caret goes back to the message field")
        XCTAssertEqual(workspace.agent.draft, "a half-written follow-up")
        XCTAssertEqual(workspace.mode.aiChatSplitWidth, 520)
        XCTAssertEqual(workspace.workbench.activePane.documents.count, 2)

        workspace.mode.showEditorBesideChat()
        XCTAssertTrue(workspace.mode.showsChatEditor)
        XCTAssertEqual(workspace.workbench.activePane.selectedDocument?.url?.lastPathComponent, "A.txt")
        XCTAssertEqual(workspace.host(for: workspace.workbench.activePaneID).textView.text, edited, "the unsaved edit survived")

        for document in workspace.workbench.activePane.documents {
            workspace.closeDocument(document.id, in: workspace.workbench.activePane)
        }
        XCTAssertFalse(workspace.hasOpenDocuments)
        XCTAssertFalse(workspace.mode.showsChatEditor, "closing the last tab gives the chat the whole width")
        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertEqual(workspace.agent.draft, "a half-written follow-up")
    }

    /// An editor that is still on its way (the split opens before the file does) is not an editor whose last
    /// tab was closed.
    func testTheEditorBesideTheChatStaysWhileItsFirstFileLoads() {
        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        workspace.mode.showAIMode()
        workspace.mode.showsChatEditor = true
        workspace.agentEntry.syncChatEditor(hasDocuments: false)
        XCTAssertTrue(workspace.mode.showsChatEditor)
        workspace.agentEntry.syncChatEditor(hasDocuments: true)
        workspace.agentEntry.syncChatEditor(hasDocuments: false)
        XCTAssertFalse(workspace.mode.showsChatEditor)
    }

    /// From the expanded chat page a link docks the chat beside the file for now. The saved choice to open as a
    /// page is not changed, and Expand puts the page back.
    func testFollowingALinkFromTheChatPageDocksItWithoutChangingTheSavedChoice() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("page-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "hello".write(to: folder.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: folder) }

        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(folder)
        let agent = workspace.agent
        let savedChoice = agent.settings.opensAsPage
        defer { agent.settings.opensAsPage = savedChoice }
        agent.settings.opensAsPage = true
        agent.isPanelVisible = true
        XCTAssertTrue(agent.coversEditor)

        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "A.txt", line: nil, column: nil))
        XCTAssertTrue(agent.settings.opensAsPage, "the saved choice is untouched")
        XCTAssertTrue(agent.isDocked)
        XCTAssertFalse(agent.coversEditor)
        XCTAssertTrue(agent.isPanelVisible, "the chat is still there, beside the file")
        XCTAssertEqual(workspace.activeSelectedDocument?.url?.lastPathComponent, "A.txt")

        agent.expandOverEditor()
        XCTAssertTrue(agent.coversEditor, "Expand puts the page back")

        // Closing the chat forgets the temporary dock too.
        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "A.txt", line: nil, column: nil))
        XCTAssertTrue(agent.isDocked)
        agent.isPanelVisible = false
        agent.isPanelVisible = true
        XCTAssertTrue(agent.coversEditor, "a chat opened again is the page")
    }

    /// A link to a file that is not in the project says so instead of doing nothing.
    func testAMissingLinkedFileShowsAToast() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(folder)
        workspace.mode.showAIMode()

        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: "docs/NOPE.md", line: nil, column: nil))
        XCTAssertEqual(workspace.agent.toast?.title, "docs/NOPE.md is not a file in this project")
        XCTAssertEqual(workspace.agent.toast?.kind, .error)
        XCTAssertFalse(workspace.mode.showsChatEditor, "nothing opened, so no editor appears")
    }

    /// A link to a file that exists but is outside the project (absolute, `~`, `..`) still opens when clicked.
    func testALinkedFileOutsideTheProjectStillOpens() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let project = base.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let outside = base.appendingPathComponent("PLAN.md")
        try "plan".write(to: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: base) }

        XCTAssertNil(IDEAgentFileLinks.resolve(outside.path, under: project), "not a project file, so not a chip")
        XCTAssertEqual(IDEAgentFileLinks.resolveAnywhere(outside.path, under: project)?.path, outside.path)
        XCTAssertEqual(IDEAgentFileLinks.resolveAnywhere("../PLAN.md", under: project)?.path, outside.path)
        XCTAssertEqual(IDEAgentFileLinks.resolveAnywhere(outside.absoluteString, under: project)?.path, outside.path)
        XCTAssertNil(IDEAgentFileLinks.resolveAnywhere(base.path, under: project), "a folder is not a file")
        XCTAssertNil(IDEAgentFileLinks.resolveAnywhere("/nope/NOPE.md", under: project))

        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(project)
        workspace.mode.showAIMode()
        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: outside.path, line: nil, column: nil))
        XCTAssertNil(workspace.agent.toast, "it opened, no error")
        XCTAssertEqual(workspace.activeSelectedDocument?.url?.standardizedFileURL.path, outside.path)
    }

    // MARK: - Model setup

    /// An on-device choice with no model is never usable, whether or not this machine can run MLX.
    private let unusableChoice = IDEAIModelChoice(provider: .mlx, model: "")

    func testTheSetupSheetOpensByItselfOnceWhenTheModelIsUnusable() async {
        let workspace = makeWorkspace()
        workspace.agent.selected.modelChoice = unusableChoice
        workspace.mode.showAIMode(tab: .code)
        XCTAssertNotNil(workspace.aiMode.modelSetupHint(for: .code))

        await workspace.aiMode.offerModelSetupIfNeeded()
        XCTAssertEqual(workspace.aiMode.modelSetup, .code)

        workspace.aiMode.modelSetup = nil
        await workspace.aiMode.offerModelSetupIfNeeded()
        XCTAssertNil(workspace.aiMode.modelSetup, "dismissed once: it does not come back by itself")

        workspace.aiMode.requestModelSetup(for: .chat)
        XCTAssertEqual(workspace.aiMode.modelSetup, .chat, "the button and Send still open it")
    }

    func testAnAllowedAgentIsListedButNotChosenForTheUser() async {
        let workspace = makeWorkspace()
        let settings = workspace.agent.settings
        let savedAgents = settings.acpAgents, savedAllowed = settings.acpAllowedAgentIDs
        let savedActive = settings.acpActiveAgentID
        defer {
            settings.acpAgents = savedAgents
            settings.acpAllowedAgentIDs = savedAllowed
            settings.acpActiveAgentID = savedActive
            workspace.teardown()
        }
        let agent = IDEACPDefinition(name: "Mine", command: "/bin/cat", args: [])
        settings.acpAgents = [agent]
        settings.acpAllowedAgentIDs = [agent.id]
        settings.acpActiveAgentID = nil
        workspace.agent.selected.modelChoice = unusableChoice
        workspace.mode.showAIMode(tab: .code)

        await workspace.aiMode.offerModelSetupIfNeeded()
        XCTAssertEqual(workspace.aiMode.modelSetup, .code, "the sheet asks, with the agent listed first")
        XCTAssertNil(workspace.agent.selected.modelChoice?.acpAgentID)
    }

    func testTheSetupSheetStaysClosedOutsideAIMode() async {
        let workspace = makeWorkspace()
        workspace.agent.selected.modelChoice = unusableChoice
        await workspace.aiMode.offerModelSetupIfNeeded()
        XCTAssertNil(workspace.aiMode.modelSetup)
        XCTAssertFalse(workspace.aiMode.hasOfferedModelSetup)
    }

    func testChoosingAModelInTheSetupSheetSetsItForTheTabThatAsked() {
        let workspace = makeWorkspace()
        let saved = IDEAISettings.shared.codeChoice
        defer { IDEAISettings.shared.codeChoice = saved }
        let choice = IDEAIModelChoice(provider: .ollama, model: "qwen3:8b")

        workspace.aiMode.selectModel(choice, for: .code)
        XCTAssertEqual(workspace.agent.selected.modelChoice, choice)
        XCTAssertEqual(workspace.agent.newChatChoice, choice)
        XCTAssertEqual(IDEAISettings.shared.codeChoice, choice)
    }
}

// swiftlint:enable type_body_length
