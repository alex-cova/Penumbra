import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// The window's one palette: created once, pointed at the active pane, and what the entry points do
/// when a list cannot be shown. A recording host, no window.
@MainActor
final class IDEPaletteControllerTests: XCTestCase {
    private final class FakeHost: FakeEditorWindow, IDEPaletteHost {
        var editor: TextView?
        var configured = 0
        var activeDocumentIsBinary = false
        var hexGoToOffsets = 0
        var noToolWindows = 0
        var structureSidebars = 0

        override var activeEditor: IDEEditorHandle? {
            editor.map { IDEEditorHandle(textView: $0, url: nil) }
        }

        func configurePalette(_ palette: CommandPaletteController) { configured += 1 }
        func showHexGoToOffset() { hexGoToOffsets += 1 }
        func notifyNoToolWindows() { noToolWindows += 1 }
        func showStructureSidebar() { structureSidebars += 1 }
    }

    private var host: FakeHost!
    private var palette: IDEPaletteController!

    private func makeTextView() -> TextView {
        TextView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
    }

    override func setUp() async throws {
        host = FakeHost(root: URL(fileURLWithPath: "/tmp/project"))
        host.editor = makeTextView()
        palette = IDEPaletteController()
        palette.attach(host: host)
    }

    func testThePaletteIsCreatedOnceAndConfiguredOnce() {
        XCTAssertNil(palette.current)
        let first = palette.shared(for: makeTextView())
        let second = palette.shared(for: makeTextView())
        XCTAssertTrue(first === second)
        XCTAssertTrue(palette.current === first)
        XCTAssertEqual(host.configured, 1)
    }

    func testRetargetingPointsThePaletteAtTheFolder() {
        let view = makeTextView()
        let shared = palette.shared(for: view)
        XCTAssertNil(shared.workspaceRoot, "a new palette is not told the folder until it is retargeted")
        palette.retarget(to: makeTextView())
        XCTAssertEqual(shared.workspaceRoot, host.projectRootURL)
        palette.projectRootChanged(nil)
        XCTAssertNil(shared.workspaceRoot)
    }

    func testAnEntryPointCreatesThePaletteAgainstTheActiveEditor() {
        palette.showQuickOpen()
        XCTAssertNotNil(palette.current)
        XCTAssertEqual(host.configured, 1)
    }

    func testWithNoActiveEditorNothingIsCreated() {
        host.editor = nil
        palette.showCommandPalette()
        palette.showGoToSymbol()
        XCTAssertNil(palette.current)
        XCTAssertEqual(host.configured, 0)
    }

    func testToolWindowsTellsTheWindowWhenThereAreNone() {
        palette.showToolWindows()
        XCTAssertEqual(host.noToolWindows, 1)
    }

    func testFileStructureFallsBackToTheStructureSidebar() {
        palette.showFileStructure()
        XCTAssertEqual(host.structureSidebars, 1)
    }

    func testGoToLineInAHexTabAsksTheWindowForAnOffsetInstead() {
        host.activeDocumentIsBinary = true
        palette.showGoToLine()
        XCTAssertEqual(host.hexGoToOffsets, 1)
        XCTAssertNil(palette.current, "the palette is not opened for a hex tab")
        host.activeDocumentIsBinary = false
        palette.showGoToLine()
        XCTAssertEqual(host.hexGoToOffsets, 1)
        XCTAssertNotNil(palette.current)
    }
}
