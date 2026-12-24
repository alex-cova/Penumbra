import XCTest
@testable import Penumbra

final class KeymapOverrideTests: XCTestCase {
    private func stroke(_ text: String) -> KeyStroke { KeyStroke(binding: text)! }

    func testAKnownCommandReplacesThePresetBinding() {
        var map = Keymap.intelliJ
        let issues = map.applyOverrides([("cmd+shift+y", "selectLines")])
        XCTAssertEqual(issues, [])
        XCTAssertEqual(map.action(for: stroke("cmd+shift+y")), .selectLines)
    }

    func testAnUnknownCommandIsReportedAndLeavesTheKeyAlone() {
        var map = Keymap.default_
        let before = map.action(for: stroke("cmd+f"))
        let issues = map.applyOverrides([("cmd+f", "toggleFindPanl")])
        XCTAssertEqual(issues.map(\.kind), [.unknownCommand])
        XCTAssertEqual(map.action(for: stroke("cmd+f")), before, "a typo must not silently unbind the key")
    }

    func testAnInvalidKeyIsReported() {
        var map = Keymap.default_
        XCTAssertEqual(map.applyOverrides([("cmd+nonsense", "selectLines"), ("", "selectLines")]).map(\.kind), [.invalidKey, .invalidKey])
    }

    func testRemovingAnUnboundKeyIsReported() {
        var map = Keymap()
        XCTAssertEqual(map.applyOverrides([("cmd+shift+y", "-")]).map(\.kind), [.nothingToRemove])
    }

    func testRemovingABoundKeyWorks() {
        var map = Keymap.default_
        XCTAssertEqual(map.applyOverrides([("cmd+f", "-")]), [])
        XCTAssertNil(map.action(for: stroke("cmd+f")))
    }

    func testASingleChordThatBeginsAChordedBindingIsRefused() {
        var map = Keymap.default_ // cmd+k cmd+d is bound
        let issues = map.applyOverrides([("cmd+k", "selectLines")])
        XCTAssertEqual(issues.count, 1)
        guard case .shadowsChordedBinding = issues[0].kind else { return XCTFail("\(issues)") }
        XCTAssertEqual(map.action(for: stroke("cmd+k cmd+d")), .skipCurrentOccurrence)
        XCTAssertNil(map.action(for: stroke("cmd+k")))
    }

    func testAChordWhoseFirstChordIsBoundAloneIsRefused() {
        var map = Keymap.default_
        XCTAssertNotNil(map.action(for: stroke("cmd+f")))
        let issues = map.applyOverrides([("cmd+f cmd+x", "selectLines")])
        XCTAssertEqual(issues.map(\.kind), [.firstChordIsBoundOnItsOwn(map.action(for: stroke("cmd+f"))!)])
    }

    func testLaterEntriesStillApplyAfterABadOne() {
        var map = Keymap()
        let issues = map.applyOverrides([("bad key", "selectLines"), ("cmd+y", "selectLines")])
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(map.action(for: stroke("cmd+y")), .selectLines)
    }

    func testEveryActionAPresetBindsIsAKnownBuiltIn() {
        let known = EditorActionID.allBuiltIn
        for (name, preset) in [("default", Keymap.default_), ("sublime", Keymap.sublime), ("vsCode", Keymap.vsCode), ("intelliJ", Keymap.intelliJ)] {
            let unknown = Set(preset.bindings.values).subtracting(known)
            XCTAssertTrue(unknown.isEmpty, "\(name) binds actions with no built-in title: \(unknown.map(\.rawValue).sorted())")
        }
    }

    func testRemovingABracketKeyRemovesThePresetsBinding() {
        var map = Keymap.sublime
        XCTAssertEqual(map.applyOverrides([("cmd+opt+[", "-"), ("cmd+k cmd+[", "-")]).map(\.kind), [.nothingToRemove])
        XCTAssertNil(map.action(for: KeyStroke(KeyChord(code: 0x21, [.command, .option]))))
        XCTAssertEqual(map.action(for: KeyStroke(KeyChord(code: 0x1E, [.command, .option]))), .expandRegion)
    }
}
