import XCTest
@testable import Umbra

/// Settings takes the keyboard when it opens, and its sidebar moves like the other lists.
@MainActor
final class IDEPreferencesKeyboardTests: XCTestCase, @unchecked Sendable {
    private var workspace: IDEWorkspace!

    override func setUp() async throws {
        await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            workspace = IDEWorkspace()
            workspace.bootstrap()
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.windowWillClose()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
    }

    func testArrowKeysStayOnTheEndsOfTheSettingsSidebar() {
        let pages = IDEPreferencesDomain.ordered(with: [])
        XCTAssertEqual(IDEPreferencesDomain.moving(from: .general, in: pages, by: -1), .general)
        XCTAssertEqual(IDEPreferencesDomain.moving(from: .general, in: pages, by: 1), .editor)
        XCTAssertEqual(IDEPreferencesDomain.moving(from: .agent, in: pages, by: 1), .agent)
        XCTAssertEqual(IDEPreferencesDomain.moving(from: .agent, in: pages, by: -1), .privacy)
    }

    func testReturnInSearchOpensThePageNamedOverOneThatOnlyMentionsIt() {
        let pages = IDEPreferencesDomain.ordered(with: [])
        func target(_ query: String) -> IDEPreferencesDomain? {
            IDEPreferencesDomain.submitTarget(for: query, in: pages.filter { $0.matches(query) })
        }
        XCTAssertEqual(target("Agent"), .agent)
        XCTAssertEqual(target(" terminal "), .terminal)
        XCTAssertEqual(target("ghostty"), .general)
        XCTAssertEqual(target(""), .general)
        XCTAssertNil(target("no such setting"))
    }

    func testAnUnknownPageStartsFromTheFirstVisibleRow() {
        let pages = [IDEPreferencesDomain.editor, IDEPreferencesDomain.saving]
        let moved = IDEPreferencesDomain.moving(from: .agent, in: pages, by: 1)
        XCTAssertEqual(moved, .saving)
    }

    func testOpeningSettingsLeavesEditorStateAlone() {
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let selected = workspace.workbench.activePane.selectedDocumentID
        workspace.showSettings()
        XCTAssertTrue(host.textView.participatesInKeyViewLoop)
        XCTAssertFalse(workspace.isEditorCoveredByOverlay)
        XCTAssertEqual(workspace.workbench.activePane.selectedDocumentID, selected)
        IDESettingsPresentation.shared.clearContext()
    }

    func testSettingsRequestsUseTheSamePresentationAndUpdateContext() {
        let presentation = IDESettingsPresentation()
        var opens = 0
        presentation.setOpenWindowAction { opens += 1 }
        let other = IDEWorkspace()
        presentation.open(from: workspace)
        XCTAssertTrue(presentation.workspace === workspace)
        presentation.open(from: other)
        XCTAssertTrue(presentation.workspace === other)
        XCTAssertEqual(opens, 2)
        presentation.clearContext()
        XCTAssertNil(presentation.workspace)
    }

    func testTheAgentPageTakesTheEditorOutOfTheKeyLoopAndClosingItBringsItBack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-key-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        workspace.project.setRoot(directory)
        let settings = workspace.agent.settings
        let original = settings.opensAsPage
        defer { settings.opensAsPage = original }
        settings.opensAsPage = true
        let host = workspace.host(for: workspace.workbench.activePaneID)

        workspace.agent.showPanel()
        XCTAssertTrue(workspace.isEditorCoveredByOverlay)
        XCTAssertFalse(host.textView.participatesInKeyViewLoop, "no wait for SwiftUI's next update")

        workspace.agentEntry.hidePage()
        XCTAssertFalse(workspace.isEditorCoveredByOverlay)
        XCTAssertTrue(host.textView.participatesInKeyViewLoop, "re-enabled before the editor is focused")
    }

    func testADockedAgentPanelLeavesTheEditorInTheKeyLoop() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-docked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        workspace.project.setRoot(directory)
        let settings = workspace.agent.settings
        let original = settings.opensAsPage
        defer { settings.opensAsPage = original }
        settings.opensAsPage = false
        let host = workspace.host(for: workspace.workbench.activePaneID)

        workspace.agent.showPanel()

        XCTAssertFalse(workspace.isEditorCoveredByOverlay)
        XCTAssertTrue(host.textView.participatesInKeyViewLoop)
    }

    func testExplorerFilterEscapeClearsBeforeItDismisses() {
        XCTAssertTrue(IDEExplorerFilterEscape.shouldClearQuery("Main"))
        XCTAssertTrue(IDEExplorerFilterEscape.shouldClearQuery("  foo  "))
        XCTAssertFalse(IDEExplorerFilterEscape.shouldClearQuery(""))
        XCTAssertFalse(IDEExplorerFilterEscape.shouldClearQuery("   "))
    }
}
