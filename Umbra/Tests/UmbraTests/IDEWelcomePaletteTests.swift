@testable import Umbra
import XCTest

/// The welcome page's text has to be readable over its backdrop, and every animated backdrop is dark.
final class IDEWelcomePaletteTests: XCTestCase {
    func testALightThemeKeepsTheDarkPaletteOverAnAnimatedBackdrop() {
        for background in IDEWelcomeBackground.allCases where background != .none {
            let scheme = IDEWelcomePalette.scheme(for: background, under: IDEUmbraLightUIColorScheme.shared)
            XCTAssertTrue(scheme.isDark, "\(background)")
        }
    }

    func testAPlainBackdropFollowsTheTheme() {
        XCTAssertFalse(IDEWelcomePalette.scheme(for: .none, under: IDEUmbraLightUIColorScheme.shared).isDark)
    }

    func testADarkThemeIsLeftAlone() {
        let dark = IDEUmbraUIColorScheme.shared
        XCTAssertEqual(IDEWelcomePalette.scheme(for: .starfield, under: dark).id, dark.id)
    }
}
