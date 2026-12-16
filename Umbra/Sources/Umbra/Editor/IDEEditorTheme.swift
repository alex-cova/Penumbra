import AppKit
import Penumbra

/// Builds and holds the active Penumbra editor theme from user preferences.
final class IDEEditorTheme: @unchecked Sendable {
    static let shared = IDEEditorTheme()

    private var theme: PaletteTheme
    private var isDark: Bool
    private var fallback: (dark: Bool, theme: PaletteTheme)?

    var current: PaletteTheme { theme }

    /// The id of the palette the editor was last built with.
    private(set) var themeID = ThemeCatalog.defaultDarkID

    private init() {
        let palette = ThemeCatalog.palette(id: ThemeCatalog.defaultDarkID, fallbackDark: true)
        isDark = palette.isDark
        theme = PaletteTheme(
            size: 13,
            palette: palette,
            font: IDEEditorFonts.nsFont(familyName: IDEEditorFonts.defaultFamilyName, size: 13).withLigatures(false)
        )
    }

    func rebuild(themeID: String, fontSize: Double, fontName: String, ligatures: Bool = false, scaleMarkdownHeadings: Bool = true) {
        var palette = ThemeCatalog.palette(id: themeID, fallbackDark: true)
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            palette = palette.withIncreasedContrast()
        }
        self.themeID = themeID
        isDark = palette.isDark
        fallback = nil
        theme = PaletteTheme(
            size: CGFloat(fontSize),
            palette: palette,
            font: IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize)).withLigatures(ligatures),
            markupStyle: scaleMarkdownHeadings ? .default : .none
        )
    }

    /// Syntax colours for a surface that is light or dark whatever the editor theme is: the chat takes its
    /// background from the UI scheme, which is chosen apart from the editor theme, so a dark theme's pale
    /// colours would land on white. The editor's own theme when its brightness already matches; otherwise
    /// the default theme of the wanted brightness, in the editor's font. The fallback is kept until the
    /// next `rebuild` or a change of brightness, because `MarkdownPreviewRasterCache` holds highlights for one
    /// theme instance and a new one on every call would empty it each time.
    func syntaxTheme(dark: Bool) -> PaletteTheme {
        if isDark == dark {
            return theme
        }
        if let fallback, fallback.dark == dark {
            return fallback.theme
        }
        var palette = ThemeCatalog.palette(id: dark ? ThemeCatalog.defaultDarkID : ThemeCatalog.defaultLightID, fallbackDark: dark)
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            palette = palette.withIncreasedContrast()
        }
        let made = PaletteTheme(size: theme.font.pointSize, palette: palette, font: theme.font)
        fallback = (dark, made)
        return made
    }
}
