import AppKit
import EditorIntelligence
@testable import Penumbra
import XCTest

@MainActor
final class PopupChromeThemeTests: XCTestCase {
    private let anchor = EditorIntelligence.TextRange(
        start: TextPosition(line: 0, column: 0, utf16Offset: 0),
        end: TextPosition(line: 0, column: 0, utf16Offset: 0)
    )

    func testLayerPopupsUseTheThemeAndItsAppearance() {
        let background = NSColor(rgb: 0x1E1F22)
        let theme = PaletteChromeTheme(panelBackground: background)
        let hover = HoverWindowView(model: HoverWindowModel(contents: "", anchorRange: anchor))
        let navigation = NavigationChoicesView()
        let actions = CodeActionView()
        let chip = InlineCompletionChipView()
        hover.chromeTheme = theme
        navigation.chromeTheme = theme
        actions.chromeTheme = theme
        chip.chromeTheme = theme

        for view in [hover, navigation, actions, chip] as [NSView] {
            XCTAssertEqual(view.layer?.backgroundColor, background.cgColor, "\(type(of: view))")
            XCTAssertEqual(view.appearance?.name, .darkAqua, "\(type(of: view))")
        }
    }

    func testUnthemedPopupResolvesSystemColorsAgainstItsOwnAppearance() throws {
        let view = CodeActionView()
        view.appearance = NSAppearance(named: .darkAqua)
        try XCTUnwrap(NSAppearance(named: .aqua)).performAsCurrentDrawingAppearance {
            view.chromeTheme.applyPanelColors(to: view, background: .controlBackgroundColor)
        }

        let components = try XCTUnwrap(view.layer?.backgroundColor?.components)
        XCTAssertLessThan(try XCTUnwrap(components.first), 0.5)
    }

    func testLightBackgroundPicksTheLightAppearance() {
        XCTAssertEqual(PaletteChromeTheme(panelBackground: .white).appearance?.name, .aqua)
        XCTAssertNil(PaletteChromeTheme().appearance)
    }
}
