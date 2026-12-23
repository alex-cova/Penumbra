import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest
@testable import Umbra

@MainActor
final class IDESwiftEditorAidsTests: XCTestCase {
    func testTheExpansionKeyKnowsBothLanguagesWords() {
        let preferences = IDEPreferences.shared
        let (java, swift) = (preferences.javaPostfix, preferences.swiftPostfix)
        defer { (preferences.javaPostfix, preferences.swiftPostfix) = (java, swift) }
        preferences.javaPostfix = .standard
        preferences.swiftPostfix = true
        XCTAssertTrue(preferences.postfixExpansionSettings.templateKeys.contains("guardlet"))
        var off = preferences.javaPostfix
        off.isEnabled = false
        preferences.javaPostfix = off
        XCTAssertTrue(preferences.postfixExpansionSettings.isEnabled)
        XCTAssertEqual(preferences.postfixExpansionSettings.templateKeys, Set(SwiftPostfixTemplates.keys))
        preferences.swiftPostfix = false
        XCTAssertFalse(preferences.postfixExpansionSettings.isEnabled)
    }

    func testCodeVisionSwitchesUseTheLanguageKeys() {
        let preferences = IDEPreferences.shared
        let before = preferences.swiftCodeVisionUsages
        defer { preferences.swiftCodeVisionUsages = before }
        preferences.swiftCodeVisionUsages = true
        XCTAssertTrue(IDEPreferences.currentSwiftCodeVisionOptions().usages)
        XCTAssertTrue(IDELanguageEditorPreferences.codeVisionUsages(for: "swift"))
        XCTAssertTrue(preferences.areCodeVisionLensesEnabled)
    }
}
