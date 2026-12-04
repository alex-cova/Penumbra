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
