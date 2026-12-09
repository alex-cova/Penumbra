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
