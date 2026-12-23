import Penumbra
@testable import Umbra
import XCTest

@MainActor
final class IDEMatchSystemAppearanceTests: XCTestCase {
    /// Runs `body` with matching on and puts the shared preferences and their stored values back.
    private func withMatching(_ body: (IDEPreferences) throws -> Void) rethrows {
        let preferences = IDEPreferences.shared
        let keys = ["matchesSystemAppearance", "appearancePair", "uiColorSchemeID", "themeID"].map { "com.umbra.editor." + $0 }
        let stored = keys.map { UserDefaults.standard.object(forKey: $0) }
        let (matches, pair, scheme, theme) = (
            preferences.matchesSystemAppearance, preferences.appearancePair, preferences.uiColorSchemeID, preferences.themeID)
        defer {
            preferences.matchesSystemAppearance = matches
            preferences.appearancePair = pair
            preferences.uiColorSchemeID = scheme
            preferences.themeID = theme
            for (key, value) in zip(keys, stored) { UserDefaults.standard.set(value, forKey: key) }
        }
        preferences.matchesSystemAppearance = true
        preferences.appearancePair = .standard
        try body(preferences)
    }

    func testBothThemesFollowTheSystem() {
        withMatching { preferences in
            preferences.systemAppearanceDidChange(isDark: false)
            XCTAssertEqual(preferences.uiColorSchemeID, "umbra-light")
            XCTAssertEqual(preferences.themeID, ThemeCatalog.defaultLightID)
            XCTAssertFalse(IDEAppearance.scheme.isDark)
            preferences.systemAppearanceDidChange(isDark: true)
            XCTAssertEqual(preferences.uiColorSchemeID, IDEUIColorSchemeCatalog.defaultID)
            XCTAssertEqual(preferences.themeID, ThemeCatalog.defaultDarkID)
        }
    }

    func testNothingFollowsWhileMatchingIsOff() {
        withMatching { preferences in
            preferences.systemAppearanceDidChange(isDark: true)
            preferences.matchesSystemAppearance = false
            preferences.systemAppearanceDidChange(isDark: false)
            XCTAssertEqual(preferences.uiColorSchemeID, IDEUIColorSchemeCatalog.defaultID)
        }
    }

    func testAnOlderSessionDoesNotBringTheOtherThemeBack() {
        withMatching { preferences in
            preferences.systemAppearanceDidChange(isDark: true)
            let darkSession = preferences.snapshot()
            preferences.systemAppearanceDidChange(isDark: false)
            preferences.restore(from: darkSession)
            XCTAssertEqual(preferences.themeID, ThemeCatalog.defaultLightID)
        }
    }

    func testTheFirstPairKeepsTheThemesInUse() {
        let pair = IDEAppearancePair.seeded(ui: "resharper-day-missing", editor: ThemeCatalog.defaultLightID)
        XCTAssertEqual(pair.light.editor, ThemeCatalog.defaultLightID)
        XCTAssertEqual(pair.dark.editor, ThemeCatalog.defaultDarkID)
        let light = IDEReSharperDayUIColorScheme.shared.id
        XCTAssertEqual(IDEAppearancePair.seeded(ui: light, editor: ThemeCatalog.defaultDarkID).light.ui, light)
    }

    func testIncreaseContrastMakesSecondaryTextAndEdgesStronger() {
        for scheme in IDEUIColorSchemeCatalog.all {
            let strong = scheme.withIncreasedContrast()
            XCTAssertGreaterThanOrEqual(Self.contrast(strong.muted, strong.panel), 7, scheme.name)
            XCTAssertGreaterThan(Self.contrast(strong.border, strong.panel), Self.contrast(scheme.border, scheme.panel), scheme.name)
            XCTAssertGreaterThanOrEqual(
                Self.contrast(strong.foreground, strong.panel), Self.contrast(scheme.foreground, scheme.panel), scheme.name)
        }
    }

    func testSecondaryTextIsReadableInEveryTheme() {
        for scheme in IDEUIColorSchemeCatalog.all {
            for (name, surface) in [("panel", scheme.panel), ("editor", scheme.editor), ("sidebar", scheme.sidebar)] {
                XCTAssertGreaterThanOrEqual(Self.contrast(scheme.muted, surface), 4.5, "\(scheme.name) muted on \(name)")
            }
        }
    }

    /// WCAG 2 contrast ratio.
    private static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        func luminance(_ color: UInt32) -> Double {
            let parts = [16, 8, 0].map { shift -> Double in
                let value = Double((color >> UInt32(shift)) & 0xFF) / 255
                return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
        }
        let pair = [luminance(first), luminance(second)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
}
