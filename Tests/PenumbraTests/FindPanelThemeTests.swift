import AppKit
@testable import Penumbra
import XCTest

@MainActor
final class FindPanelThemeTests: XCTestCase {
    func testPaletteThemeFindBarUsesPaletteColorsWhateverTheSystemAppearance() throws {
        for isDark in [true, false] {
            let id = isDark ? ThemeCatalog.defaultDarkID : ThemeCatalog.defaultLightID
            let palette = ThemeCatalog.palette(id: id, fallbackDark: isDark)
            let theme = PaletteTheme(palette: palette, postscriptName: nil)
            let bar = FindPanelBarView()
            // The opposite of the theme, as when macOS is in the other mode.
            bar.appearance = NSAppearance(named: isDark ? .aqua : .darkAqua)

            bar.apply(theme: theme)

            XCTAssertEqual(bar.layer?.backgroundColor, NSColor(rgb: palette.gutterBackground).cgColor)
            XCTAssertEqual(bar.appearance?.name, isDark ? .darkAqua : .aqua)
        }
    }
}
