import Foundation
import XCTest
@testable import Umbra

/// The startup mode (Terminal, Agentic or IDE) decides what a window with nothing to restore opens
/// as. Terminal mode is the bottom panel's shells covering the window; opening a file leaves it.
@MainActor
final class IDEStartupModeTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private var savedMode: IDEStartupMode!
    private var savedEmptyFile = false

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedMode = IDEPreferences.shared.startupMode
            savedEmptyFile = IDEPreferences.shared.opensWithEmptyFile
            IDEPreferences.shared.opensWithEmptyFile = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("startup-mode-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.windowWillClose()
            workspace = nil
            IDEPreferences.shared.startupMode = savedMode
            IDEPreferences.shared.opensWithEmptyFile = savedEmptyFile
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeWorkspace(startingIn mode: IDEStartupMode) -> IDEWorkspace {
        IDEPreferences.shared.startupMode = mode
        let made = IDEWorkspace()
        made.bootstrap()
        workspace = made
        return made
    }

    private func makeFile(_ name: String = "a.txt") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try "hello".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func shellTabs(_ workspace: IDEWorkspace) -> [IDETerminalTab] {
        workspace.bottomPanel.tabs.filter { $0.agentCommandID == nil }
    }

    // MARK: Preference

    func testTheDefaultIsIDEAndTheChoiceIsKeptOnThisMac() {
        XCTAssertEqual(IDEStartupMode.default, .ide)
        IDEPreferences.shared.startupMode = .terminal
        XCTAssertEqual(UserDefaults.standard.string(forKey: "com.umbra.editor.startupMode"), "terminal")
        IDEPreferences.shared.startupMode = .agentic
        XCTAssertEqual(UserDefaults.standard.string(forKey: "com.umbra.editor.startupMode"), "agentic")
    }

    func testEveryModeMapsToAWindowMode() {
        XCTAssertEqual(IDEStartupMode.terminal.windowMode, .terminal)
        XCTAssertEqual(IDEStartupMode.agentic.windowMode, .ai)
        XCTAssertEqual(IDEStartupMode.ide.windowMode, .editor)
    }

    // MARK: Opening

    func testIDEOpensTheEditorAsBefore() {
        let workspace = makeWorkspace(startingIn: .ide)

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertTrue(workspace.showsWelcome)
        XCTAssertFalse(workspace.bottomPanel.isVisible)
    }

    func testTerminalOpensAFullWindowShell() {
        let workspace = makeWorkspace(startingIn: .terminal)

        XCTAssertEqual(workspace.mode.current, .terminal)
        XCTAssertTrue(workspace.mode.isTerminalMode)
        XCTAssertTrue(workspace.bottomPanel.isVisible)
        XCTAssertTrue(workspace.bottomPanel.isExpanded)
        XCTAssertEqual(workspace.bottomPanel.selectedTab, .terminal)
        XCTAssertEqual(shellTabs(workspace).count, 1)
        XCTAssertTrue(workspace.isEditorCoveredByOverlay, "the editor leaves the key-view loop")
    }

    func testAgenticOpensAIModeOnCode() {
        let workspace = makeWorkspace(startingIn: .agentic)

        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertEqual(workspace.mode.aiTab, .code)
        XCTAssertFalse(workspace.mode.isTerminalMode)
    }

    func testOpenWithEmptyFileOnlyAppliesToIDE() {
        IDEPreferences.shared.opensWithEmptyFile = true

        let ide = makeWorkspace(startingIn: .ide)
        XCTAssertEqual(ide.workbench.allDocuments().count, 1, "IDE keeps the Untitled tab")
        ide.windowWillClose()

        let terminal = makeWorkspace(startingIn: .terminal)
        XCTAssertTrue(terminal.workbench.allDocuments().isEmpty)
        XCTAssertEqual(terminal.mode.current, .terminal)
    }

    // MARK: Leaving and coming back

    func testOpeningAFileLeavesTerminalModeAndTheShellStaysDocked() async throws {
        let workspace = makeWorkspace(startingIn: .terminal)
        let shell = try XCTUnwrap(shellTabs(workspace).first)
        let url = try makeFile()

        await workspace.openDocument(from: url)

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertTrue(workspace.bottomPanel.isVisible, "the terminal stays, docked under the editor")
        XCTAssertFalse(workspace.bottomPanel.isExpanded)
        XCTAssertEqual(workspace.workbench.activePane.selectedDocument?.url?.standardizedFileURL, url.standardizedFileURL)
        XCTAssertFalse(workspace.isEditorCoveredByOverlay)

        workspace.mode.toggleTerminalMode()

        XCTAssertEqual(workspace.mode.current, .terminal)
        XCTAssertTrue(workspace.bottomPanel.isExpanded)
        XCTAssertEqual(shellTabs(workspace).map(\.id), [shell.id], "the same shell, so nothing restarted")
    }

    func testANewUntitledFileAndADiffLeaveTerminalMode() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.newFile()

        XCTAssertEqual(workspace.mode.current, .editor)
    }

    func testOpeningAFolderKeepsTerminalMode() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.openProjectFolder(directory)

        XCTAssertEqual(workspace.mode.current, .terminal)
        XCTAssertEqual(workspace.project.rootURL?.standardizedFileURL, directory.standardizedFileURL)
        workspace.teardown()
    }

    func testTheEditorButtonAndTheAIButtonLeaveTerminalMode() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.mode.showEditorMode()
        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertFalse(workspace.bottomPanel.isExpanded)

        workspace.mode.showTerminalMode()
        XCTAssertEqual(workspace.mode.current, .terminal)

        workspace.mode.showAIMode(tab: .code)
        XCTAssertEqual(workspace.mode.current, .ai)
        XCTAssertFalse(workspace.bottomPanel.isExpanded, "AI mode does not sit over an expanded panel")
    }

    func testTogglingTheTerminalAwayInTerminalModeShowsTheEditorWithoutIt() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.terminal.toggleTerminal()

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertFalse(workspace.bottomPanel.isVisible)
        XCTAssertFalse(workspace.bottomPanel.isExpanded)
    }

    func testRestoringThePanelSizeLeavesTerminalMode() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.terminal.toggleBottomPanelExpanded()

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertTrue(workspace.bottomPanel.isVisible)
        XCTAssertFalse(workspace.bottomPanel.isExpanded)
    }

    func testClosingTheLastShellReturnsToTheEditor() throws {
        let workspace = makeWorkspace(startingIn: .terminal)
        let shell = try XCTUnwrap(shellTabs(workspace).first)

        workspace.terminal.closeTerminalTab(shell.id)

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertFalse(workspace.bottomPanel.isExpanded)
        XCTAssertTrue(workspace.showsWelcome)
    }

    func testHideAllToolWindowsLeavesTerminalMode() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.sidebar.toggleAllToolWindows()

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertFalse(workspace.bottomPanel.isExpanded)
    }

    func testAPanelSizeFromTheMenuLeavesTerminalModeAtThatSize() {
        let workspace = makeWorkspace(startingIn: .terminal)

        workspace.terminal.applyTerminalSize(.third)

        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertTrue(workspace.bottomPanel.isVisible)
        XCTAssertFalse(workspace.bottomPanel.isExpanded)
    }

    func testThePaletteCommandToggles() {
        let workspace = makeWorkspace(startingIn: .ide)
        let command = workspace.palette.current!.commandRegistry.command(id: "app.toggleTerminalMode")
        XCTAssertEqual(command?.title, "Toggle Terminal Mode")

        command?.action()
        XCTAssertEqual(workspace.mode.current, .terminal)
        command?.action()
        XCTAssertEqual(workspace.mode.current, .editor)
    }

    // MARK: Sessions

    func testASavedTerminalWindowComesBackInTerminalModeWhateverTheStartupMode() async throws {
        let first = makeWorkspace(startingIn: .terminal)
        let session = first.makeSession()
        XCTAssertEqual(session.windowMode, .terminal)
        first.windowWillClose()

        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(IDEWindowSession.self, from: data)
        XCTAssertEqual(decoded.windowMode, .terminal)

        let second = makeWorkspace(startingIn: .ide)
        XCTAssertEqual(second.mode.current, .editor)
        await second.persistence.restoreAndWait(decoded)

        XCTAssertEqual(second.mode.current, .terminal)
        XCTAssertTrue(second.bottomPanel.isVisible)
        XCTAssertTrue(second.bottomPanel.isExpanded)
        XCTAssertEqual(shellTabs(second).count, 1)
    }

    func testASavedEditorWindowStaysAnEditorWindowWhateverTheStartupMode() async throws {
        let first = makeWorkspace(startingIn: .ide)
        let session = first.makeSession()
        XCTAssertEqual(session.windowMode, .editor)
        first.windowWillClose()

        let second = makeWorkspace(startingIn: .terminal)
        XCTAssertEqual(second.mode.current, .terminal)
        await second.persistence.restoreAndWait(session)

        XCTAssertEqual(second.mode.current, .editor, "a restored window keeps the mode it was saved in")
        XCTAssertFalse(second.bottomPanel.isExpanded)
    }

    func testAnOlderSessionWithoutAModeDecodesAsTheEditor() throws {
        let old = try JSONDecoder().decode(IDEWindowSession.self, from: Data(#"{"sidebarWidth":250}"#.utf8))
        XCTAssertNil(old.windowMode)

        let future = try JSONDecoder().decode(
            IDEWindowSession.self, from: Data(#"{"sidebarWidth":250,"windowMode":"hologram"}"#.utf8))
        XCTAssertNil(future.windowMode)
    }

    // MARK: First run

    func testClosingTheFirstRunGuideAppliesTheChosenModeToABlankWindow() {
        let workspace = makeWorkspace(startingIn: .ide)
        workspace.showFirstRunGuide()
        workspace.preferences.startupMode = .terminal

        workspace.dismissFirstRunGuide()

        XCTAssertFalse(workspace.showsFirstRunGuide)
        XCTAssertEqual(workspace.mode.current, .terminal)
    }

    func testClosingTheFirstRunGuideLeavesAWindowThatAlreadyHasAFileAlone() async throws {
        let workspace = makeWorkspace(startingIn: .ide)
        await workspace.openDocument(from: try makeFile())
        workspace.showFirstRunGuide()
        workspace.preferences.startupMode = .terminal

        workspace.dismissFirstRunGuide()

        XCTAssertEqual(workspace.mode.current, .editor)
    }

    func testChoosingIDEInTheGuideDoesNotMoveAWindowOutOfAnotherMode() {
        let workspace = makeWorkspace(startingIn: .terminal)
        workspace.showFirstRunGuide()
        workspace.preferences.startupMode = .ide

        workspace.dismissFirstRunGuide()

        XCTAssertEqual(workspace.mode.current, .terminal)
    }
}
