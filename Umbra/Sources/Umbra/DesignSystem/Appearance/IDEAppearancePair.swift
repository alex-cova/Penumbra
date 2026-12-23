import Penumbra

/// The themes used while Umbra follows the system's light or dark appearance: a UI theme and an
/// editor theme for each.
struct IDEAppearancePair: Codable, Equatable, Sendable {
    struct Themes: Codable, Equatable, Sendable {
        var ui: String
        var editor: String
    }

    var light: Themes
    var dark: Themes

    static let standard = IDEAppearancePair(
        light: Themes(ui: IDEUmbraLightUIColorScheme.shared.id, editor: ThemeCatalog.defaultLightID),
        dark: Themes(ui: IDEUIColorSchemeCatalog.defaultID, editor: ThemeCatalog.defaultDarkID)
    )

    func themes(dark isDark: Bool) -> Themes { isDark ? dark : light }

    /// The pair to start from when matching is turned on: the themes in use keep their side, so the
    /// side the user has already chosen does not change.
    static func seeded(ui: String, editor: String) -> IDEAppearancePair {
        var pair = standard
        if IDEUIColorSchemeCatalog.scheme(id: ui).isDark { pair.dark.ui = ui } else { pair.light.ui = ui }
        if ThemeCatalog.palette(id: editor, fallbackDark: true).isDark { pair.dark.editor = editor } else { pair.light.editor = editor }
        return pair
    }
}
