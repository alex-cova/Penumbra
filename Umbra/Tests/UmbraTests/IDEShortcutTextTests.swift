import AppKit
@testable import Penumbra
import SwiftUI
@testable import Umbra
import XCTest

/// The shortcuts Umbra writes in its own text (welcome page, tour, tooltips, palette rows) come from
/// the current keymap, so none of them can name a key that does something else.
@MainActor
final class IDEShortcutTextTests: XCTestCase, @unchecked Sendable {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var savedPreset: KeymapPreset!
    private var savedGoToFile: GoToFileShortcut!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        await MainActor.run {
            savedPreset = IDEPreferences.shared.keymapPreset
            savedGoToFile = IDEPreferences.shared.goToFileShortcut
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            var map = Keymap()
            IDEKeybindingFile.apply([], to: &map)
            IDEPreferences.shared.keymapPreset = savedPreset
            IDEPreferences.shared.goToFileShortcut = savedGoToFile
        }
        try await super.tearDown()
    }

    func testKeysAreWrittenTheWayMenusShowThem() {
        func text(_ command: IDEMenuCommand, _ preset: KeymapPreset = .sublime) -> String? {
            IDEMenuShortcuts.displayString(for: command, in: preset)
        }
        XCTAssertEqual(text(.findInFiles), "⇧⌘F", "modifiers in the order macOS uses")
        XCTAssertEqual(text(.toggleTerminal), "⌃`")
        XCTAssertEqual(text(.toggleBreakpoint), "F3")
        XCTAssertEqual(text(.fileStructure), "⌘F12")
        XCTAssertEqual(text(.nextTerminalTab), "⌃⌥→")
        XCTAssertEqual(text(.runMarkdownWithAgent), "⌃⌘↩")
        XCTAssertEqual(text(.nextSplit, .intelliJ), "⌥⇥")
        XCTAssertEqual(text(.parameterInfo, .vsCode), "⇧⌘Space")
    }

    func testEveryShortcutHasAReadableName() {
        for preset in KeymapPreset.allCases {
            for command in IDEMenuCommand.allCases {
                guard let text = IDEMenuShortcuts.displayString(for: command, in: preset) else { continue }
                XCTAssertFalse(text.contains("#"), "\(preset): \(command) shows a key code: \(text)")
                XCTAssertFalse(
                    text.unicodeScalars.contains { (0xF700 ... 0xF8FF).contains($0.value) || $0.value < 0x20 },
                    "\(preset): \(command) shows a character no font draws"
                )
            }
        }
    }

    func testTextFollowsTheKeymap() {
        XCTAssertEqual(IDEMenuShortcuts.displayString(for: .commandPalette, in: .sublime), "⇧⌘P")
        XCTAssertEqual(IDEMenuShortcuts.displayString(for: .commandPalette, in: .intelliJ), "⇧⌘A")
        XCTAssertEqual(IDEMenuShortcuts.displayString(for: .goToSymbol, in: .vsCode), "⌘T")
        XCTAssertNil(IDEMenuShortcuts.displayString(for: .openFolder, in: .vsCode), "no key, so nothing to show")
    }

    func testGoToFileFollowsItsOwnSetting() {
        XCTAssertEqual(IDEMenuShortcuts.displayString(for: .goToFile, in: .sublime, goToFile: .commandShiftO), "⇧⌘O")
        XCTAssertEqual(IDEMenuShortcuts.displayString(for: .goToFile, in: .sublime, goToFile: .doubleShift), "⇧⇧")
        XCTAssertNil(IDEMenuShortcuts.displayString(for: .openFolder, in: .sublime, goToFile: .commandShiftO), "Go to File took its key")
    }

    func testCustomKeybindingsAreShown() {
        var map = Keymap()
        IDEKeybindingFile.apply([(key: "cmd+opt+y", command: "menu.findInFiles"), (key: "-", command: "menu.goToFile")], to: &map)
        XCTAssertEqual(IDEMenuShortcuts.displayString(for: .findInFiles, in: .sublime), "⌥⌘Y")
        XCTAssertNil(IDEMenuShortcuts.displayString(for: .goToFile, in: .sublime, goToFile: .doubleShift), "the file removed it")
    }

    /// The error widget said F2 in every keymap; F2 is Next Bookmark in the default one.
    func testNextProblemNamesTheKeyThatRunsIt() {
        let preferences = IDEPreferences.shared
        let expected: [(KeymapPreset, String)] = [(.sublime, "F4"), (.default_, "F4"), (.intelliJ, "F2"), (.vsCode, "F8")]
        for (preset, key) in expected {
            preferences.keymapPreset = preset
            XCTAssertEqual(IDEMenuShortcuts.nextProblemKey(), key, preset.title)
        }
    }

    func testLabelLeavesOutAMissingKey() {
        XCTAssertEqual(IDEMenuShortcuts.label("Type Hierarchy", key: "⌃H"), "Type Hierarchy (⌃H)")
        XCTAssertEqual(IDEMenuShortcuts.label("Type Hierarchy", key: nil), "Type Hierarchy")
    }

    // MARK: Palette

    private func makeRegistry() -> CommandRegistry {
        IDEWorkspace.isSessionPersistenceEnabled = false
        let workspace = IDEWorkspace()
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let controller = CommandPaletteController(textView: TextView())
        workspace.configurePalette(controller)
        return controller.commandRegistry
    }

    func testPaletteRowsShowTheCurrentKeyWithoutRegisteringAgain() {
        let registry = makeRegistry()
        IDEPreferences.shared.keymapPreset = .sublime
        XCTAssertEqual(registry.command(id: "app.toggleSidebar")?.shortcutDisplay, "⌘0")
        XCTAssertEqual(registry.command(id: "app.toggleProblems")?.shortcutDisplay, "⇧⌘M")
        IDEPreferences.shared.keymapPreset = .intelliJ
        XCTAssertEqual(registry.command(id: "app.toggleSidebar")?.shortcutDisplay, "⌘1")
        XCTAssertEqual(registry.command(id: "app.toggleProblems")?.shortcutDisplay, "⌘6")
    }

    /// Two rows with one name cannot be told apart. `Toggle Bookmark` in a hex editor and the like
    /// are registered only while that editor is open.
    func testPaletteTitlesAreUnique() {
        let commands = makeRegistry().commands
        let titles = Dictionary(grouping: commands) { $0.title.lowercased() }.filter { $0.value.count > 1 }
        XCTAssertEqual(titles.mapValues { $0.map(\.id) }, [:])
    }

    func testRenamedCommandsAreStillFoundByTheirOldNames() {
        let registry = makeRegistry()
        for (query, id) in [
            ("Toggle Source Control", "app.toggleSourceControl"),
            ("Toggle Gradle Sidebar", "app.toggleGradleSidebar"),
            ("Agent: Compact", "agent.compact"),
            ("Java: Run with Coverage", "app.java.runWithCoverage")
        ] {
            XCTAssertEqual(registry.filtered(query: query).first?.id, id, query)
        }
    }
}
