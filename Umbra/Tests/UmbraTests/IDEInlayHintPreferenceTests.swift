import XCTest
import JavaIntelligence
import Penumbra
@testable import Umbra

/// Each kind of Java inlay hint has its own setting, and the provider reads them as they are now.
@MainActor
final class IDEInlayHintPreferenceTests: XCTestCase, @unchecked Sendable {
    private var original: (Bool, Bool, Bool)?
    private var originalCodeVision: (Bool, Bool)?

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            let preferences = IDEPreferences.shared
            original = (preferences.javaInlayHints, preferences.javaInlayVariableTypes, preferences.javaInlayLambdaTypes)
            originalCodeVision = (preferences.javaCodeVisionUsages, preferences.javaCodeVisionImplementations)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            if let original {
                let preferences = IDEPreferences.shared
                preferences.javaInlayHints = original.0
                preferences.javaInlayVariableTypes = original.1
                preferences.javaInlayLambdaTypes = original.2
            }
            if let originalCodeVision {
                let preferences = IDEPreferences.shared
                preferences.javaCodeVisionUsages = originalCodeVision.0
                preferences.javaCodeVisionImplementations = originalCodeVision.1
            }
        }
        super.tearDown()
    }

    /// Server code lenses add rows above lines, so they are asked for, never assumed.
    func testLanguageServerCodeLensesAreOptInAndPersist() {
        let preferences = IDEPreferences.shared
        let key = "com.umbra.editor.lspCodeLensEnabled"
        let previous = preferences.lspCodeLensEnabled
        defer { preferences.lspCodeLensEnabled = previous }

        preferences.lspCodeLensEnabled = true
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
        preferences.restoreInlayHintDefaults()
        XCTAssertFalse(preferences.lspCodeLensEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key))
    }

    func testHintsAreRequestedWhenAnyKindIsOn() {
        let preferences = IDEPreferences.shared
        preferences.javaInlayHints = false
        preferences.javaInlayVariableTypes = false
        preferences.javaInlayLambdaTypes = false
        XCTAssertFalse(preferences.areInlayHintsEnabled)

        preferences.javaInlayVariableTypes = true
        XCTAssertTrue(preferences.areInlayHintsEnabled)
        preferences.javaInlayVariableTypes = false
        preferences.javaInlayLambdaTypes = true
        XCTAssertTrue(preferences.areInlayHintsEnabled)
    }

    func testProviderOptionsFollowTheSettingsAtCallTime() {
        let preferences = IDEPreferences.shared
        preferences.javaInlayHints = true
        preferences.javaInlayVariableTypes = true
        preferences.javaInlayLambdaTypes = false
        XCTAssertEqual(
            IDEPreferences.currentJavaInlayHintOptions(),
            JavaInlayHintOptions(parameterNames: true, variableTypes: true, lambdaParameterTypes: false)
        )

        preferences.javaInlayHints = false
        preferences.javaInlayLambdaTypes = true
        XCTAssertEqual(
            IDEPreferences.currentJavaInlayHintOptions(),
            JavaInlayHintOptions(parameterNames: false, variableTypes: true, lambdaParameterTypes: true)
        )
    }

    func testImplicitConversionHintsAreOffByDefaultAndFollowTheirSetting() {
        let preferences = IDEPreferences.shared
        let saved = preferences.javaInlayConversions
        defer { preferences.javaInlayConversions = saved }
        preferences.javaInlayConversions = true
        XCTAssertTrue(IDEPreferences.currentJavaInlayHintOptions().implicitConversions)
        preferences.restoreInlayHintDefaults()
        XCTAssertFalse(preferences.javaInlayConversions)
        XCTAssertFalse(IDEPreferences.currentJavaInlayHintOptions().implicitConversions)
    }

    func testChipColorSettingsReachTheTextViewAndRestoreToTheThemesLook() {
        let preferences = IDEPreferences.shared
        let saved = (preferences.inlayHintsForeground, preferences.inlayHintsDistinguishTypes)
        defer { (preferences.inlayHintsForeground, preferences.inlayHintsDistinguishTypes) = saved }
        preferences.inlayHintsForeground = InlayHintForeground.accent.rawValue
        preferences.inlayHintsDistinguishTypes = true
        let textView = TextView()
        preferences.apply(to: textView)
        XCTAssertEqual(textView.inlayHintsForeground, .accent)
        XCTAssertTrue(textView.inlayHintsDistinguishTypes)
        preferences.restoreInlayHintDefaults()
        XCTAssertEqual(preferences.inlayHintsForeground, InlayHintForeground.theme.rawValue)
        XCTAssertFalse(preferences.inlayHintsDistinguishTypes)
    }

    func testCodeVisionLabelsHaveTheirOwnSettings() {
        let preferences = IDEPreferences.shared
        preferences.javaCodeVisionUsages = false
        preferences.javaCodeVisionImplementations = false
        XCTAssertFalse(preferences.areCodeVisionLensesEnabled)

        preferences.javaCodeVisionImplementations = true
        XCTAssertTrue(preferences.areCodeVisionLensesEnabled)
        XCTAssertEqual(IDEPreferences.currentJavaCodeVisionOptions(), JavaCodeVisionOptions(usages: false, implementations: true))

        preferences.javaCodeVisionUsages = true
        XCTAssertEqual(IDEPreferences.currentJavaCodeVisionOptions(), JavaCodeVisionOptions(usages: true, implementations: true))
    }
}
