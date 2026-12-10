@preconcurrency import AppKit

/// Host-provided chrome for the palette and the workspace search panel.
///
/// Both views paint their own chrome instead of inheriting it, so a host with a custom UI theme
/// (rather than the system appearance) can match them to it: every slot is the host's color, and
/// a `nil` slot keeps the view's built-in system color. A default-constructed theme therefore
/// renders exactly like today, which keeps existing hosts and tests unchanged.
///
/// Fill the slots from the host's UI scheme and re-apply on scheme change; the views redraw
/// themselves (the palette through ``CommandPaletteController/applyPaletteChromeTheme(_:)``).
public struct PaletteChromeTheme {
    /// The panel's fill. When set, the vibrancy material is hidden for a solid themed panel.
    public var panelBackground: NSColor?
    public var panelBorder: NSColor?
    public var queryBackground: NSColor?
    public var queryBorder: NSColor?
    public var queryFocusedBorder: NSColor?
    /// Titles, the query text, and the navigation title.
    public var text: NSColor?
    /// Icons, hints, headers, locations, and the footer legend.
    public var mutedText: NSColor?
    /// The query focus ring, matched-text highlights, selection fill, and tab fill.
    public var accent: NSColor?

    public init(
        panelBackground: NSColor? = nil,
        panelBorder: NSColor? = nil,
        queryBackground: NSColor? = nil,
        queryBorder: NSColor? = nil,
        queryFocusedBorder: NSColor? = nil,
        text: NSColor? = nil,
        mutedText: NSColor? = nil,
        accent: NSColor? = nil
    ) {
        self.panelBackground = panelBackground
        self.panelBorder = panelBorder
        self.queryBackground = queryBackground
        self.queryBorder = queryBorder
        self.queryFocusedBorder = queryFocusedBorder
        self.text = text
        self.mutedText = mutedText
        self.accent = accent
    }
}
