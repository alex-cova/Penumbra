import XCTest
@testable import Umbra

final class IDESidePanelFitTests: XCTestCase {
    private func fit(row: Double, sidebar: Double, project: Double) -> IDESidePanelFit {
        IDESidePanelFit(rowWidth: row, panels: [
            .init(panel: .sidebar, width: sidebar),
            .init(panel: .project, width: project),
        ])
    }

    func testPanelsThatFitKeepTheirWidths() {
        let fit = fit(row: 1200, sidebar: 220, project: 400)
        XCTAssertEqual(fit.width(of: .sidebar, stored: 0), 220)
        XCTAssertEqual(fit.width(of: .project, stored: 0), 400)
    }

    func testWidestPanelGivesWayFirst() {
        // 960 - 4 gaps - 240 for the editor leaves 696.
        let fit = fit(row: 960, sidebar: 220, project: 700)
        XCTAssertEqual(fit.width(of: .sidebar, stored: 0), 220)
        XCTAssertEqual(fit.width(of: .project, stored: 0), 476, accuracy: 1)
    }

    func testTwoWidePanelsShareTheRoom() {
        let fit = fit(row: 960, sidebar: 800, project: 700)
        XCTAssertEqual(fit.width(of: .sidebar, stored: 0), 348, accuracy: 1)
        XCTAssertEqual(fit.width(of: .project, stored: 0), 348, accuracy: 1)
    }

    func testPanelsStopAtTheirMinimum() {
        let fit = fit(row: 500, sidebar: 800, project: 700)
        XCTAssertEqual(fit.width(of: .sidebar, stored: 0), IDEAppearance.Spacing.sidebarMinWidth)
        XCTAssertEqual(fit.width(of: .project, stored: 0), IDEAppearance.Spacing.sidebarMinWidth)
    }

    func testDragLimitLeavesTheOtherPanelAndTheEditor() {
        let fit = fit(row: 1200, sidebar: 220, project: 400)
        XCTAssertEqual(fit.maxWidth(of: .project), 1200 - 24 - 240 - 220)
        XCTAssertEqual(fit.maxWidth(of: .sidebar), 1200 - 24 - 240 - 400)
    }

    func testUnmeasuredRowChangesNothing() {
        let fit = fit(row: 0, sidebar: 800, project: 700)
        XCTAssertEqual(fit.width(of: .project, stored: 0), 700)
        XCTAssertEqual(fit.maxWidth(of: .project), IDEAppearance.Spacing.sidebarMaxWidth)
    }
}
