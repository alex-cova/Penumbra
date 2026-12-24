import Foundation
import XCTest
@testable import Umbra

/// The sidebar's tabs and Hide All Tool Windows over a recording host: no window.
@MainActor
final class IDESidebarControllerTests: XCTestCase {
    private final class FakeHost: IDESidebarHost {
        var hasSidebarContent = true
        var hasProjectSidebarContent = true
        var available: Set<IDESidebarTab> = [.explorer, .structure]
        let bottomPanel = IDEBottomPanelModel()
        var shown: [IDESidebarTab] = []
        var editorFocuses = 0
        var terminalLeaves = 0
        var saves = 0

        func isSidebarTabAvailable(_ tab: IDESidebarTab) -> Bool { available.contains(tab) }
        func sidebarTabWillShow(_ tab: IDESidebarTab) { shown.append(tab) }
        func focusActiveEditor() { editorFocuses += 1 }
        func leaveTerminalModeForEditor(focusEditor: Bool) { terminalLeaves += 1 }
        func saveSession() { saves += 1 }
    }

    private var host: FakeHost!
    private var sidebar: IDESidebarController!

    override func setUp() async throws {
        host = FakeHost()
        sidebar = IDESidebarController()
        sidebar.attach(host: host)
    }

    func testShowingATabSelectsItRevealsTheSidebarAndSaves() {
        sidebar.showSidebarTab(.structure)
        XCTAssertEqual(sidebar.activeSidebarTab, .structure)
        XCTAssertTrue(sidebar.showsSidebar)
        XCTAssertEqual(host.shown, [.structure])
        XCTAssertEqual(host.saves, 1)
    }

    func testAnUnavailableTabIsNotShown() {
        sidebar.showSidebarTab(.changes)
        XCTAssertFalse(sidebar.isSidebarVisible)
        XCTAssertEqual(host.shown, [])
    }

    func testTheShortcutOfTheShownTabHidesTheSidebarAndRestoresTheEditor() {
        sidebar.showSidebarTab(.structure)
        sidebar.toggleSidebarTab(.structure)
        XCTAssertFalse(sidebar.isSidebarVisible)
        XCTAssertEqual(host.editorFocuses, 1)
        sidebar.toggleSidebarTab(.structure)
        XCTAssertTrue(sidebar.isSidebarVisible)
        XCTAssertEqual(sidebar.pendingSidebarFocusTab, .structure)
    }

    func testAClosedTabLeavesTheBarAndComesBackThroughThePlusMenu() {
        sidebar.showSidebarTab(.structure)
        sidebar.closeSidebarTab(.structure)
        XCTAssertFalse(sidebar.sidebarTabs.contains(.structure))
        XCTAssertEqual(sidebar.reopenableSidebarTabs, [.structure])
        XCTAssertEqual(sidebar.activeSidebarTab, .explorer)
    }

    func testFocusRequestsAreConsumedOnce() {
        sidebar.requestSidebarFocus()
        XCTAssertTrue(sidebar.consumeSidebarFocusIfNeeded(for: .explorer))
        XCTAssertFalse(sidebar.consumeSidebarFocusIfNeeded(for: .explorer))
    }

    func testAPaneThatFillsLongAfterItWasAskedForDoesNotTakeTheKeyboard() {
        sidebar.requestSidebarFocus()
        let later = ContinuousClock.now + IDESidebarController.sidebarFocusRequestLifetime + .seconds(1)
        XCTAssertFalse(sidebar.consumeSidebarFocusIfNeeded(for: .explorer, at: later))
        XCTAssertNil(sidebar.pendingSidebarFocusTab, "the old request is dropped, not kept for the next mount")
    }

    func testNothingShowsWithoutContent() {
        host.hasSidebarContent = false
        sidebar.isSidebarVisible = true
        XCTAssertFalse(sidebar.showsSidebar)
    }

    func testRestoringHiddenPanelClearsExpansionMadeWhileToolsWereHidden() {
        sidebar.isSidebarVisible = true
        sidebar.toggleAllToolWindows()
        host.bottomPanel.isVisible = true
        host.bottomPanel.isExpanded = true
        sidebar.toggleAllToolWindows()
        XCTAssertFalse(host.bottomPanel.isVisible)
        XCTAssertFalse(host.bottomPanel.isExpanded)
    }

    func testHideAllToolWindowsBringsBackExactlyWhatWasShowing() {
        sidebar.isSidebarVisible = true
        sidebar.isProjectSidebarVisible = false
        host.bottomPanel.isVisible = true
        host.bottomPanel.isExpanded = true
        sidebar.toggleAllToolWindows()
        XCTAssertFalse(sidebar.isSidebarVisible)
        XCTAssertFalse(host.bottomPanel.isVisible)
        sidebar.toggleAllToolWindows()
        XCTAssertTrue(sidebar.isSidebarVisible)
        XCTAssertFalse(sidebar.isProjectSidebarVisible)
        XCTAssertTrue(host.bottomPanel.isVisible)
        XCTAssertTrue(host.bottomPanel.isExpanded)
        XCTAssertEqual(host.terminalLeaves, 2)
    }

    func testChoosingTheOpenProjectPanelReturnsTheKeyboardWithoutHidingIt() {
        sidebar.isProjectSidebarVisible = true
        sidebar.showAndFocusProjectSidebar()
        XCTAssertTrue(sidebar.isProjectSidebarVisible)
        XCTAssertTrue(sidebar.consumeProjectSidebarFocusIfNeeded())
        sidebar.isProjectSidebarVisible = false
        sidebar.showAndFocusProjectSidebar()
        XCTAssertTrue(sidebar.isProjectSidebarVisible)
        XCTAssertTrue(sidebar.consumeProjectSidebarFocusIfNeeded())
    }
}
