import XCTest
import Penumbra
@testable import Umbra

final class IDEKeybindingFileTests: XCTestCase {
    func testEntriesApplyAndProblemsAreRecorded() {
        var map = Keymap.default_
        let before = map.action(for: KeyStroke(binding: "cmd+f")!)
        IDEKeybindingFile.apply([("cmd+shift+y", "selectLines"), ("cmd+f", "toggleFindPanl"), ("nonsense+", "selectLines")], to: &map)
        XCTAssertEqual(map.action(for: KeyStroke(binding: "cmd+shift+y")!), .selectLines)
        XCTAssertEqual(map.action(for: KeyStroke(binding: "cmd+f")!), before)
        XCTAssertEqual(IDEKeybindingFile.lastIssues.map(\.kind), [.unknownCommand, .invalidKey])
    }

    func testACleanSetOfEntriesLeavesNoIssues() {
        var map = Keymap.default_
        IDEKeybindingFile.apply([("cmd+shift+y", "selectLines")], to: &map)
        XCTAssertTrue(IDEKeybindingFile.lastIssues.isEmpty)
    }

    func testAMenuCommandChangesThatItemAndLeavesTheEditorKeymap() {
        var map = Keymap.default_
        let find = map.action(for: KeyStroke(binding: "cmd+f")!)
        defer { IDEKeybindingFile.apply([], to: &map) }
        IDEKeybindingFile.apply([("cmd+shift+y", "menu.find")], to: &map)
        XCTAssertEqual(IDEKeybindingFile.menuOverride(for: .find), "cmd+shift+y")
        XCTAssertEqual(map.action(for: KeyStroke(binding: "cmd+f")!), find)
        XCTAssertNil(map.action(for: KeyStroke(binding: "cmd+shift+y")!))
        XCTAssertEqual(
            IDEMenuShortcuts.bindingString(of: IDEMenuShortcuts.shortcut(for: .find, in: .sublime)),
            "cmd+shift+y"
        )
        IDEKeybindingFile.apply([], to: &map)
        XCTAssertNil(IDEKeybindingFile.menuOverride(for: .find))
        XCTAssertEqual(
            IDEMenuShortcuts.bindingString(of: IDEMenuShortcuts.shortcut(for: .find, in: .sublime)),
            "cmd+f"
        )
        XCTAssertTrue(IDEKeybindingFile.lastIssues.isEmpty)
    }

    // MARK: - Menu items

    private func menuKey(_ command: IDEMenuCommand, in preset: KeymapPreset = .sublime) -> String {
        IDEMenuShortcuts.bindingString(of: IDEMenuShortcuts.shortcut(for: command, in: preset))
    }

    func testMenuItemsAcceptFunctionKeysAndArrows() {
        var map = Keymap.default_
        defer { IDEKeybindingFile.apply([], to: &map) }
        for key in ["f5", "cmd+shift+f12", "cmd+opt+left", "ctrl+pagedown", "cmd+return", "opt+tab", "ctrl+opt+space", "cmd+forwarddelete"] {
            IDEKeybindingFile.apply([(key, "menu.nextSplit")], to: &map)
            XCTAssertTrue(IDEKeybindingFile.lastIssues.isEmpty, key)
            XCTAssertEqual(KeyStroke(binding: menuKey(.nextSplit)), KeyStroke(binding: key), key)
        }
    }

    func testAMenuItemCannotTakeAPlainEditingKey() {
        var map = Keymap.default_
        defer { IDEKeybindingFile.apply([], to: &map) }
        for key in ["return", "tab", "shift+tab", "space", "escape", "up", "shift+left", "delete"] {
            IDEKeybindingFile.apply([(key, "menu.nextSplit")], to: &map)
            XCTAssertEqual(IDEKeybindingFile.lastIssues.map(\.kind), [.invalidKey], key)
            XCTAssertNil(IDEMenuShortcuts.shortcut(for: .nextSplit, in: .sublime), key)
        }
    }

    func testEveryPresetMenuKeyCanBeWrittenInTheFile() {
        for preset in KeymapPreset.allCases {
            for command in IDEMenuCommand.allCases {
                guard let shortcut = IDEMenuShortcuts.shortcut(for: command, in: preset) else { continue }
                let text = IDEMenuShortcuts.bindingString(of: shortcut)
                guard let stroke = KeyStroke(binding: text) else { XCTFail("\(preset) \(command): \(text)"); continue }
                XCTAssertEqual(IDEMenuShortcuts.keyboardShortcut(for: stroke.chords[0]), shortcut, "\(preset) \(command)")
            }
        }
    }

    func testAKeyGivenToAMenuItemLeavesTheItemThatHadIt() {
        var map = Keymap.default_
        defer { IDEKeybindingFile.apply([], to: &map) }
        XCTAssertEqual(menuKey(.goToSymbol), "cmd+r")
        IDEKeybindingFile.apply([("cmd+r", "menu.runLastConfiguration")], to: &map)
        XCTAssertEqual(menuKey(.runLastConfiguration), "cmd+r")
        XCTAssertEqual(menuKey(.goToSymbol), "")
        IDEKeybindingFile.apply([], to: &map)
        XCTAssertEqual(menuKey(.goToSymbol), "cmd+r")
    }

    func testAKeyGivenToAnEditorActionIsNotShadowedByTheMenu() {
        var map = Keymap.default_
        defer { IDEKeybindingFile.apply([], to: &map) }
        IDEKeybindingFile.apply([("cmd+r", "reformatCode"), ("cmd+0 cmd+1", "selectLines"), ("cmd+l", "goToLine")], to: &map)
        XCTAssertTrue(IDEKeybindingFile.lastIssues.isEmpty)
        XCTAssertEqual(menuKey(.goToSymbol), "")
        XCTAssertEqual(menuKey(.toggleSidebar), "", "⌘0 now begins a chord")
        XCTAssertEqual(menuKey(.goToLine), "cmd+l", "repeating the preset's own binding changes nothing")
        XCTAssertEqual(menuKey(.save), "cmd+s")
    }
}

final class IDEEnterContinuationConfigurationTests: XCTestCase {
    func testMarkdownContinuesListsAndCommentLanguagesContinueComments() {
        XCTAssertTrue(IDESmartKeysConfiguration.make(language: "markdown").continuesMarkdownListsOnEnter)
        XCTAssertFalse(IDESmartKeysConfiguration.make(language: "java").continuesMarkdownListsOnEnter)
        XCTAssertTrue(IDESmartKeysConfiguration.make(language: "java").continuesLineCommentsOnEnter)
    }

    func testProseAndDataLanguagesContinueNothing() {
        let plain = IDESmartKeysConfiguration.make(language: "plain")
        XCTAssertFalse(plain.continuesLineCommentsOnEnter)
        XCTAssertFalse(plain.continuesMarkdownListsOnEnter)
    }
}
