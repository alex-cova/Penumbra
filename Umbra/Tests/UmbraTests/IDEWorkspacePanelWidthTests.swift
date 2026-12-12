import Foundation
import XCTest
@testable import Umbra

/// The panel widths a window saves must be the ones it shows: `persistence.save()` is called from
/// dozens of places that know nothing about the sidebar, so the workspace has to hold the widths.
@MainActor
final class IDEWorkspacePanelWidthTests: XCTestCase, @unchecked Sendable {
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

    func testASessionMadeWithNoArgumentsCarriesTheWorkspacesOwnSizes() {
        let workspace = IDEWorkspace()
        workspace.sidebar.sidebarWidth = 333
        workspace.sidebar.projectSidebarWidth = 277
        workspace.bottomPanel.height = 410

        let session = workspace.makeSession()

        XCTAssertEqual(session.sidebarWidth, 333)
        XCTAssertEqual(session.projectSidebarWidth, 277)
        XCTAssertEqual(session.terminalHeight, 410)
    }

    func testExplicitSizesWinOverTheWorkspacesOwn() {
        let workspace = IDEWorkspace()
        workspace.sidebar.sidebarWidth = 333

        let session = workspace.makeSession(sidebarWidth: 250)

        XCTAssertEqual(session.sidebarWidth, 250)
    }

    func testSeedingTakesBothWidthsFromTheSavedSession() {
        let workspace = IDEWorkspace()
        let saved = IDEWindowSession(sidebarWidth: 301, projectSidebarWidth: 288)

        workspace.seedPanelWidths(from: saved)

        XCTAssertEqual(workspace.sidebar.sidebarWidth, 301)
        XCTAssertEqual(workspace.sidebar.projectSidebarWidth, 288)
        // What gets written next is what was seeded, not the default.
        XCTAssertEqual(workspace.makeSession().sidebarWidth, 301)
        XCTAssertEqual(workspace.makeSession().projectSidebarWidth, 288)
    }

    func testAnUntouchedWorkspaceStartsAtTheDefaultWidths() {
        let workspace = IDEWorkspace()

        XCTAssertEqual(workspace.sidebar.sidebarWidth, IDEAppearance.Spacing.sidebarWidth)
        XCTAssertEqual(workspace.sidebar.projectSidebarWidth, IDEAppearance.Spacing.sidebarWidth)
    }
}
