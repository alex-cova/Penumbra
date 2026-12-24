import Foundation
import XCTest
@testable import Umbra

/// Tool-window shortcuts focus the pane they show and restore the editor when they hide it.
/// Mouse clicks on the tab bar (`showSidebarTab`) leave the keyboard where it is.
@MainActor
final class IDESidebarFocusTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("sidebar-focus-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.bootstrap()
            workspace.project.setRoot(directory)
            workspace.sidebar.isSidebarVisible = true
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.windowWillClose()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testShowingASidebarTabRequestsFocusOnThatTab() {
        XCTAssertTrue(workspace.sidebar.showsSidebar)
        workspace.sidebar.toggleSidebarTab(.structure)

        XCTAssertTrue(workspace.sidebar.isSidebarVisible)
        XCTAssertEqual(workspace.sidebar.selectedSidebarTab, .structure)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .structure)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 1)
    }

    func testShowingBookmarksOrHistoryRequestsFocusOnThatTab() {
        for tab in [IDESidebarTab.bookmarks, .history] {
            workspace.sidebar.showSidebarTab(.explorer)
            workspace.sidebar.pendingSidebarFocusTab = nil
            workspace.sidebar.toggleSidebarTab(tab)
            XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, tab, tab.rawValue)
            XCTAssertTrue(workspace.sidebar.consumeSidebarFocusIfNeeded(for: tab), tab.rawValue)
        }
    }

    func testHidingASidebarTabClearsTheFocusRequest() {
        workspace.sidebar.toggleSidebarTab(.structure)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 1)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .structure)

        workspace.sidebar.toggleSidebarTab(.structure)

        XCTAssertFalse(workspace.sidebar.isSidebarVisible)
        XCTAssertNil(workspace.sidebar.pendingSidebarFocusTab)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 1, "hiding does not bump the request")
    }

    func testSwitchingTabsRequestsFocusOnTheNewTab() {
        workspace.sidebar.toggleSidebarTab(.structure)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .structure)

        workspace.sidebar.toggleSidebarTab(.explorer)

        XCTAssertTrue(workspace.sidebar.isSidebarVisible)
        XCTAssertEqual(workspace.sidebar.selectedSidebarTab, .explorer)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .explorer)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 2)
    }

    func testClickingATabDoesNotRequestFocus() {
        workspace.sidebar.showSidebarTab(.structure)

        XCTAssertEqual(workspace.sidebar.selectedSidebarTab, .structure)
        XCTAssertTrue(workspace.sidebar.isSidebarVisible)
        XCTAssertNil(workspace.sidebar.pendingSidebarFocusTab)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 0)
    }

    func testToggleSidebarShowRequestsFocus() {
        workspace.sidebar.isSidebarVisible = false
        workspace.sidebar.toggleSidebar()

        XCTAssertTrue(workspace.sidebar.isSidebarVisible)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .explorer)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 1)
    }

    func testToggleSidebarHideClearsTheFocusRequest() {
        workspace.sidebar.toggleSidebar()

        XCTAssertFalse(workspace.sidebar.isSidebarVisible)
        XCTAssertNil(workspace.sidebar.pendingSidebarFocusTab)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 0)
    }

    func testConsumingFocusClearsThePendingTab() {
        workspace.sidebar.toggleSidebarTab(.structure)
        XCTAssertTrue(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .structure))
        XCTAssertNil(workspace.sidebar.pendingSidebarFocusTab)
        XCTAssertFalse(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .structure))
        XCTAssertFalse(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .explorer))
    }

    func testAConsumedRequestIsNotTakenByAnotherTab() {
        workspace.sidebar.toggleSidebarTab(.structure)
        XCTAssertFalse(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .explorer))
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .structure)
        XCTAssertTrue(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .structure))
    }

    func testGoToToolWindowFocusesTheChosenSidebarTab() {
        let structure = workspace.toolWindowEntries().first { $0.id == "structure" }
        XCTAssertNotNil(structure)
        structure?.action()

        XCTAssertEqual(workspace.sidebar.selectedSidebarTab, .structure)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .structure)
        XCTAssertEqual(workspace.sidebar.sidebarFocusRequestID, 1)
    }

    func testToggleProjectSidebarShowRequestsFocus() {
        workspace.sidebar.isProjectSidebarVisible = false
        workspace.sidebar.toggleProjectSidebar()

        XCTAssertTrue(workspace.sidebar.isProjectSidebarVisible)
        XCTAssertTrue(workspace.sidebar.wantsProjectSidebarFocus)
        XCTAssertEqual(workspace.sidebar.projectSidebarFocusRequestID, 1)
    }

    func testToggleProjectSidebarHideClearsTheFocusRequest() {
        workspace.sidebar.isProjectSidebarVisible = true
        workspace.sidebar.toggleProjectSidebar()

        XCTAssertFalse(workspace.sidebar.isProjectSidebarVisible)
        XCTAssertFalse(workspace.sidebar.wantsProjectSidebarFocus)
        XCTAssertEqual(workspace.sidebar.projectSidebarFocusRequestID, 0)
    }

    func testGoToToolWindowFocusesABottomTabAndKeepsItOpen() {
        let problems = workspace.toolWindowEntries().first { $0.id == "problems" }
        XCTAssertNotNil(problems)
        problems?.action()
        XCTAssertTrue(workspace.bottomTabs.isToolWindowOpen(.problems))
        XCTAssertTrue(workspace.bottomPanel.consumeFocusRequest(for: .problems))

        problems?.action()
        XCTAssertTrue(workspace.bottomTabs.isToolWindowOpen(.problems), "choosing an open window never hides it")
        XCTAssertTrue(workspace.bottomPanel.consumeFocusRequest(for: .problems))
    }

    func testRecentFilesReturnsTheKeyboardToAnOpenToolWindow() {
        workspace.setToolWindow("structure", open: true)
        XCTAssertTrue(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .structure))
        workspace.setToolWindow("structure", open: true)
        XCTAssertTrue(workspace.sidebar.isSidebarVisible)
        XCTAssertTrue(workspace.sidebar.consumeSidebarFocusIfNeeded(for: .structure))
        workspace.setToolWindow("structure", open: false)
        XCTAssertFalse(workspace.sidebar.isSidebarVisible)
    }

    func testViewBreakpointsPutsTheKeyboardInTheList() {
        workspace.viewBreakpoints()
        XCTAssertEqual(workspace.sidebar.selectedSidebarTab, .breakpoints)
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .breakpoints)
    }
}
