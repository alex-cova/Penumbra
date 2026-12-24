import SwiftUI
@testable import Umbra
import XCTest

/// What the theme colours have to do in every scheme: status text that can be read, on a panel and on a
/// selected row, and selected or active fills that can be told from what they sit on.
@MainActor
final class IDEVisualTokenTests: XCTestCase {
    private static var textRoles: [(String, KeyPath<IDEUIColorScheme, UInt32>)] { [
        ("muted", \.muted), ("error", \.error), ("success", \.success), ("warning", \.warning),
        ("gitModified", \.gitModified), ("gitAdded", \.gitAdded), ("gitUntracked", \.gitUntracked),
        ("gitConflict", \.gitConflict), ("sourceRoot", \.sourceRoot), ("testSourceRoot", \.testSourceRoot),
        ("resourcesFolder", \.resourcesFolder)
    ] }

    func testStatusColoursReadAsTextOnEverySurface() {
        for scheme in IDEUIColorSchemeCatalog.all {
            for (surfaceName, surface) in [("panel", scheme.panel), ("editor", scheme.editor), ("sidebar", scheme.sidebar)] {
                for (name, role) in Self.textRoles {
                    XCTAssertGreaterThanOrEqual(
                        IDEColorContrast.ratio(scheme[keyPath: role], surface), IDEColorContrast.text,
                        "\(scheme.name): \(name) on \(surfaceName)")
                }
            }
        }
    }

    func testEveryRowColourReadsOnTheSelection() {
        for base in IDEUIColorSchemeCatalog.all {
            for scheme in [base, base.withIncreasedContrast()] {
                for (name, role) in Self.textRoles + [("foreground", \.foreground), ("accent", \.accent)] {
                    XCTAssertGreaterThanOrEqual(
                        IDEColorContrast.ratio(scheme.onSelection(role), scheme.selectionOnPanel), IDEColorContrast.text,
                        "\(scheme.name): \(name) on a selected row")
                }
            }
        }
    }

    func testSelectedAndActiveFillsShowOnWhatTheySitOn() {
        for scheme in IDEUIColorSchemeCatalog.all {
            XCTAssertGreaterThanOrEqual(
                IDEColorContrast.ratio(scheme.selectionOnPanel, scheme.panel), 1.2, "\(scheme.name): selected row")
            XCTAssertGreaterThanOrEqual(
                IDEColorContrast.ratio(scheme.panelFill, scheme.panel), 1.15, "\(scheme.name): selected tab on a panel")
            for (name, frame) in [("window", scheme.window), ("workbench", scheme.workbench)] {
                XCTAssertGreaterThanOrEqual(
                    IDEColorContrast.ratio(scheme.frameFill, frame), 1.15, "\(scheme.name): active button on the \(name)")
            }
            XCTAssertGreaterThanOrEqual(
                IDEColorContrast.ratio(scheme.muted, scheme.panelFill), 4, "\(scheme.name): secondary text on a panel fill")
        }
    }

    func testAColourThatAlreadyReadsIsLeftAlone() {
        XCTAssertEqual(IDEColorContrast.readable(0xE0E1E4, on: 0x18191B), 0xE0E1E4)
    }

    func testAColourThatDoesNotReadMovesAwayFromTheSurface() {
        let lighter = IDEColorContrast.readable(0x71A3EF, on: 0x1F416E)
        XCTAssertGreaterThan(IDEColorContrast.ratio(lighter, 0x000000), IDEColorContrast.ratio(0x71A3EF, 0x000000))
        let darker = IDEColorContrast.readable(0x9F6107, on: 0xD7E5FD)
        XCTAssertLessThan(IDEColorContrast.ratio(darker, 0x000000), IDEColorContrast.ratio(0x9F6107, 0x000000))
    }

    func testBadgeDigitsReadOnTheAccent() {
        for scheme in IDEUIColorSchemeCatalog.all {
            XCTAssertGreaterThanOrEqual(IDEColorContrast.ratio(scheme.onAccent, scheme.accent), 3, scheme.name)
        }
        XCTAssertEqual(IDEUmbraUIColorScheme.shared.onAccent, 0xFFFFFF)
    }

    /// A warning is one colour everywhere. It used to be the git "modified" blue in the Problems list and the
    /// notifications, the same colour as information, and yellow in the status bar.
    func testAWarningIsNotTheInformationColour() {
        XCTAssertEqual(IDEProblemStyle.color(for: .warning), IDEAppearance.ColorToken.warning)
        XCTAssertEqual(IDENotificationSeverity.warning.tint, IDEAppearance.ColorToken.warning)
        XCTAssertEqual(IDENotificationSeverity.success.tint, IDEAppearance.ColorToken.success)
        XCTAssertNotEqual(IDEProblemStyle.color(for: .warning), IDEProblemStyle.color(for: .information))
    }
}
