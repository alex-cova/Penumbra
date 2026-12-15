import Foundation
import XCTest
@testable import Umbra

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
