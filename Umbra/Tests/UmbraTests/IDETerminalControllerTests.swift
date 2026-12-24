import Foundation
import XCTest
@testable import Umbra

/// The bottom panel's shells over a real `IDEBottomPanelModel` and a recording host: no window, no pty.
@MainActor
final class IDETerminalControllerTests: XCTestCase {
    private final class FakeHost: IDETerminalHost {
        var isTerminalMode = false
        var showsSourceControlTab = false
        var saves = 0
        var editorFocuses = 0
        var terminalLeaves: [Bool] = []
        var shownTabs: [IDEBottomPanelTab] = []
        var autosaves = 0
        var resigns = 0

        func leaveTerminalModeForEditor(focusEditor: Bool) { terminalLeaves.append(focusEditor) }
        func focusActiveEditor() { editorFocuses += 1 }
        func resignEditorFirstResponder() { resigns += 1 }
        func saveSession() { saves += 1 }
        func autosaveBecauseFocusMoved() { autosaves += 1 }
        func makeTerminalTab(cwd: URL?) -> IDETerminalTab {
            IDETerminalTab(id: UUID(), title: "sh", workingDirectory: cwd ?? URL(fileURLWithPath: "/tmp"))
        }
        func showBottomTab(_ tab: IDEBottomPanelTab) { shownTabs.append(tab) }
        func languageModuleBottomTabs() -> [IDEBottomTabContribution] { [] }
    }

    private var panel: IDEBottomPanelModel!
    private var host: FakeHost!
    private var terminal: IDETerminalController!

    override func setUp() async throws {
        panel = IDEBottomPanelModel()
        host = FakeHost()
        terminal = IDETerminalController(bottomPanel: panel)
        terminal.attach(host: host)
    }

    func testTogglingTheFirstTimeShowsThePanelWithAShellAndFocusesIt() {
        terminal.toggleTerminal()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.tabs.count, 1)
        XCTAssertEqual(host.saves, 1)
    }

    func testTogglingAwayHidesThePanelAndReturnsToTheEditor() {
        terminal.toggleTerminal()
        terminal.toggleTerminal()
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isExpanded)
        XCTAssertEqual(host.editorFocuses, 1)
    }

    func testShowAndHideAreIdempotent() {
        terminal.showTerminal()
        terminal.showTerminal()
        XCTAssertTrue(panel.isVisible)
        terminal.hideTerminal()
        terminal.hideTerminal()
        XCTAssertFalse(panel.isVisible)
    }

    func testAddingAndSelectingTabs() {
        terminal.addTerminalTab(saveSession: false)
        terminal.addTerminalTab()
        XCTAssertEqual(panel.tabs.count, 2)
        XCTAssertEqual(host.saves, 1, "the first add asked not to save")
        let first = panel.tabs[0].id
        terminal.selectTerminalTab(first)
        XCTAssertEqual(panel.selectedTabID, first)
    }

    func testClosingTheLastShellLeavesTerminalModeAndHidesThePanel() {
        terminal.showTerminal()
        let only = panel.tabs[0].id
        terminal.closeTerminalTab(only)
        XCTAssertTrue(panel.tabs.isEmpty)
        XCTAssertEqual(host.terminalLeaves, [true])
        XCTAssertFalse(panel.isVisible)
    }

    func testClosingTheLastShellFallsBackToSourceControlWhenThereIsOne() {
        host.showsSourceControlTab = true
        terminal.showTerminal()
        terminal.closeTerminalTab(panel.tabs[0].id)
        XCTAssertEqual(host.shownTabs, [.sourceControl])
    }

    func testSplittingOpensASecondShellBesideTheFocusedOne() {
        terminal.showTerminal()
        terminal.splitTerminal(.trailing)
        XCTAssertEqual(panel.tabs.count, 2)
        XCTAssertEqual(panel.layout.paneIDs.count, 2)
    }

    func testExpandingTheVisiblePanelTakesTheKeyboardFromTheEditor() {
        terminal.showTerminal()
        terminal.toggleBottomPanelExpanded()
        XCTAssertTrue(panel.isExpanded)
        XCTAssertEqual(host.resigns, 1)
    }

    func testLeavingTerminalModeComesBeforeCollapsingTheWindowPanel() {
        terminal.showTerminal()
        host.isTerminalMode = true
        panel.isExpanded = true
        terminal.toggleBottomPanelExpanded()
        XCTAssertEqual(host.terminalLeaves, [true])
        XCTAssertTrue(panel.isExpanded, "the host leaves Terminal mode; the panel is not toggled here")
    }

    // MARK: - The keyboard

    func testShowingTheTerminalAsksForTheKeyboardOnce() {
        terminal.toggleTerminal()
        XCTAssertTrue(panel.consumeFocusRequest(for: .terminal))
        XCTAssertFalse(panel.consumeFocusRequest(for: .terminal))
    }

    func testShowingThePanelOnAReadOnlyTabFocusesThatTab() {
        panel.selectedTab = .problems
        terminal.toggleTerminal()
        XCTAssertEqual(panel.pendingFocusTab, .problems)
        XCTAssertTrue(panel.tabs.isEmpty, "no shell was asked for")
    }

    func testHidingThePanelDropsARequestNothingAnswered() {
        terminal.toggleTerminal()
        terminal.toggleTerminal()
        XCTAssertNil(panel.pendingFocusTab)
        XCTAssertFalse(panel.consumeFocusRequest(for: .terminal))
    }

    func testClosingAWaitingShellLeavesTheKeyboardInTheTabInFront() {
        terminal.addTerminalTab(saveSession: false)
        terminal.addTerminalTab(saveSession: false)
        _ = panel.consumeFocusRequest(for: .terminal)
        panel.selectedTab = .problems
        let before = panel.focusRequestID
        terminal.closeTerminalTab(panel.tabs[0].id)
        XCTAssertEqual(panel.tabs.count, 1)
        XCTAssertEqual(panel.focusRequestID, before)
    }
}
