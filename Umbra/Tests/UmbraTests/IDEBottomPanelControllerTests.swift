import Foundation
import XCTest
@testable import Umbra

/// Which bottom tab shows: the read-only tabs, the stripe toggle and the fall-back to a shell, over a
/// real `IDEBottomPanelModel` and `IDETerminalController` with a recording host. No window, no pty.
@MainActor
final class IDEBottomPanelControllerTests: XCTestCase {
    private final class FakeHost: IDEBottomPanelHost, IDETerminalHost {
        var available: Set<IDEBottomPanelTab> = [.docker, .problems]
        var saves = 0
        var gitRefreshes = 0
        var isTerminalMode = false
        var showsSourceControlTab = false

        func saveSession() { saves += 1 }
        func refreshGitStatus() { gitRefreshes += 1 }
        func isBottomTabAvailable(_ tab: IDEBottomPanelTab) -> Bool { available.contains(tab) }

        func leaveTerminalModeForEditor(focusEditor: Bool) {}
        func focusActiveEditor() {}
        func resignEditorFirstResponder() {}
        func autosaveBecauseFocusMoved() {}
        func makeTerminalTab(cwd: URL?) -> IDETerminalTab {
            IDETerminalTab(id: UUID(), title: "sh", workingDirectory: cwd ?? URL(fileURLWithPath: "/tmp"))
        }
        func showBottomTab(_ tab: IDEBottomPanelTab) {}
        func languageModuleBottomTabs() -> [IDEBottomTabContribution] { [] }
    }

    private let run = IDEBottomPanelTab("run")
    private var panel: IDEBottomPanelModel!
    private var host: FakeHost!
    private var terminal: IDETerminalController!
    private var tabs: IDEBottomPanelController!

    override func setUp() async throws {
        panel = IDEBottomPanelModel()
        host = FakeHost()
        terminal = IDETerminalController(bottomPanel: panel)
        terminal.attach(host: host)
        tabs = IDEBottomPanelController(bottomPanel: panel, terminal: terminal)
        tabs.attach(host: host)
    }

    func testShowSelectsTheTabAndRevealsThePanelOnce() {
        tabs.show(run)
        XCTAssertEqual(panel.selectedTab, run)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(host.saves, 1)
        tabs.show(.docker)
        XCTAssertEqual(panel.selectedTab, .docker)
        XCTAssertEqual(host.saves, 1, "the panel was already showing")
    }

    func testProblemsIsIgnoredWhenThereIsNothingToShow() {
        host.available = []
        tabs.show(.problems)
        XCTAssertNotEqual(panel.selectedTab, .problems)
        XCTAssertFalse(panel.isVisible)
        host.available = [.problems]
        tabs.show(.problems)
        XCTAssertEqual(panel.selectedTab, .problems)
        XCTAssertTrue(panel.isVisible)
    }

    func testSourceControlRefreshesGit() {
        tabs.show(.sourceControl)
        XCTAssertEqual(host.gitRefreshes, 1)
        tabs.show(run)
        XCTAssertEqual(host.gitRefreshes, 1)
    }

    func testStripeButtonOfTheOpenTabHidesThePanel() {
        tabs.toggleToolWindow(run)
        XCTAssertTrue(tabs.isToolWindowOpen(run))
        tabs.toggleToolWindow(run)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(tabs.isToolWindowOpen(run))
    }

    func testStripeButtonOfAnotherTabSwitchesInsteadOfHiding() {
        tabs.toggleToolWindow(run)
        tabs.toggleToolWindow(.docker)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(tabs.isSelected(.docker))
    }

    func testTerminalStripeButtonAddsAShellWhenThereIsNone() {
        XCTAssertTrue(panel.tabs.isEmpty)
        tabs.toggleToolWindow(.terminal)
        XCTAssertEqual(panel.tabs.count, 1)
        XCTAssertEqual(panel.selectedTab, .terminal)
    }

    func testTerminalStripeButtonReturnsToTheSelectedShell() {
        terminal.addTerminalTab(saveSession: false)
        let shell = panel.tabs[0].id
        tabs.show(run)
        tabs.toggleToolWindow(.terminal)
        XCTAssertEqual(panel.selectedTab, .terminal)
        XCTAssertEqual(panel.selectedTabID, shell)
        XCTAssertEqual(panel.tabs.count, 1)
    }

    func testDeselectFallsBackToTheShellOnlyForTheSelectedTab() {
        tabs.show(run)
        tabs.deselect(.docker)
        XCTAssertEqual(panel.selectedTab, run)
        tabs.deselect(run)
        XCTAssertEqual(panel.selectedTab, .terminal)
    }

    func testClosedProjectDropsRunAndCoverageAndTabsWithNothingToShow() {
        tabs.show(run)
        tabs.fallBackFromUnavailableTabs()
        XCTAssertEqual(panel.selectedTab, .terminal, "Run belongs to the project that closed")

        tabs.show(.usages)
        tabs.fallBackFromUnavailableTabs()
        XCTAssertEqual(panel.selectedTab, .terminal, "Usages has nothing to show any more")

        tabs.show(.docker)
        tabs.fallBackFromUnavailableTabs()
        XCTAssertEqual(panel.selectedTab, .docker, "Docker is always available")

        host.available.insert(.usages)
        tabs.show(.usages)
        tabs.fallBackFromUnavailableTabs()
        XCTAssertEqual(panel.selectedTab, .usages)
    }
}
