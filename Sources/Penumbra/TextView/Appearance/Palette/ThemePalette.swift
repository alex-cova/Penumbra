import AppKit
import Foundation

/// A complete color set for ``PaletteTheme``: editor chrome (gutter, line numbers,
/// selection, page guide) plus syntax roles. Colors are raw `UInt32` sRGB hex values so a
/// palette stays plain `Sendable` value data with no AppKit dependency, and can be rendered
/// by both the real Penumbra theme and a pure-SwiftUI settings preview from the same source
/// of truth.
public struct ThemePalette: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// Which appearance this palette is designed for. Used only to sort/group theme pickers —
    /// every palette remains selectable for either appearance.
    public let isDark: Bool

    // Chrome
    public let background: UInt32
    public let text: UInt32
    public let gutterBackground: UInt32
    public let gutterHairline: UInt32
    public let lineNumber: UInt32
    public let selectedLineBackground: UInt32
    public let selectedLinesLineNumber: UInt32
    public let selectedLinesGutterBackground: UInt32
    public let invisibleCharacters: UInt32
    public let pageGuideHairline: UInt32
    public let pageGuideBackground: UInt32
    public let markedTextBackground: UInt32

    // Syntax roles — matches the buckets ``PaletteTheme`` switches on.
    public let comment: UInt32
    public let constant: UInt32
    public let type: UInt32
    public let function: UInt32
    public let keyword: UInt32
    public let number: UInt32
    public let property: UInt32
    public let string: UInt32
    public let variableBuiltin: UInt32
    public let punctuation: UInt32
    /// Foreground for added lines in a diff (`@diff.plus`). Defaults to a neutral green so
    /// existing palettes built with the memberwise initializer stay source-compatible.
    public let diffPlus: UInt32
    /// Foreground for removed lines in a diff (`@diff.minus`). Defaults to a neutral red.
    public let diffMinus: UInt32
    /// Foreground for changed/renamed lines in a diff (`@diff.delta`). Defaults to a neutral amber.
    public let diffDelta: UInt32

    // Markdown roles. Optional: `nil` derives from the syntax roles above (heading → keyword,
    // quote → comment, raw → string, link URL → string, link label → property), so palettes built
    // without them still render markdown sensibly and only tuned palettes need to set them.
    public let markupHeading: UInt32?
    public let markupQuote: UInt32?
    public let markupRaw: UInt32?
    public let markupLinkURL: UInt32?
    public let markupLinkLabel: UInt32?

    /// The color a text selection shows as over ``background`` (e.g. the `SELECTION_BACKGROUND` of a
    /// JetBrains scheme). The selection overlay is drawn above the text, so ``PaletteTheme`` turns this
    /// into a translucent fill that blends to this color over the background
    /// (``overlayColor(forEffectiveSelection:over:)``). `nil` uses the shared blue
    /// (``selectionHighlightColor(isDark:)``).
    public let selectionColor: UInt32?

    public let highlights: [String: ThemeHighlightStyle]
    public let languages: [String: LanguageStyles]

    public init(
        id: String,
        name: String,
        isDark: Bool,
        background: UInt32,
        text: UInt32,
        gutterBackground: UInt32,
        gutterHairline: UInt32,
        lineNumber: UInt32,
        selectedLineBackground: UInt32,
        selectedLinesLineNumber: UInt32,
        selectedLinesGutterBackground: UInt32,
        invisibleCharacters: UInt32,
        pageGuideHairline: UInt32,
        pageGuideBackground: UInt32,
        markedTextBackground: UInt32,
        comment: UInt32,
        constant: UInt32,
        type: UInt32,
        function: UInt32,
        keyword: UInt32,
        number: UInt32,
        property: UInt32,
        string: UInt32,
        variableBuiltin: UInt32,
        punctuation: UInt32,
        diffPlus: UInt32 = 0x227D34,
        diffMinus: UInt32 = 0xC41E3A,
        diffDelta: UInt32 = 0xB36B00,
        markupHeading: UInt32? = nil,
        markupQuote: UInt32? = nil,
        markupRaw: UInt32? = nil,
        markupLinkURL: UInt32? = nil,
        markupLinkLabel: UInt32? = nil,
        selectionColor: UInt32? = nil,
        highlights: [String: ThemeHighlightStyle] = [:],
        languages: [String: LanguageStyles] = [:]
    ) {
        self.id = id
        self.name = name
        self.isDark = isDark
        self.background = background
        self.text = text
        self.gutterBackground = gutterBackground
        self.gutterHairline = gutterHairline
        self.lineNumber = lineNumber
        self.selectedLineBackground = selectedLineBackground
        self.selectedLinesLineNumber = selectedLinesLineNumber
        self.selectedLinesGutterBackground = selectedLinesGutterBackground
        self.invisibleCharacters = invisibleCharacters
        self.pageGuideHairline = pageGuideHairline
        self.pageGuideBackground = pageGuideBackground
        self.markedTextBackground = markedTextBackground
        self.comment = comment
        self.constant = constant
        self.type = type
        self.function = function
        self.keyword = keyword
        self.number = number
        self.property = property
        self.string = string
        self.variableBuiltin = variableBuiltin
        self.punctuation = punctuation
        self.diffPlus = diffPlus
        self.diffMinus = diffMinus
        self.diffDelta = diffDelta
        self.markupHeading = markupHeading
        self.markupQuote = markupQuote
        self.markupRaw = markupRaw
        self.markupLinkURL = markupLinkURL
        self.markupLinkLabel = markupLinkLabel
        self.selectionColor = selectionColor
        self.highlights = highlights
        self.languages = languages
    }

    /// Alpha of the selection overlay when a palette supplies ``selectionColor``.
    static let effectiveSelectionAlpha: CGFloat = 0.6

    /// The overlay fill that, drawn at ``effectiveSelectionAlpha`` over `background`, shows as
    /// `effective`. Channels are clamped, so a very bright `effective` on a dark background
    /// degrades to the nearest reachable color.
    static func overlayColor(forEffectiveSelection effective: UInt32, over background: UInt32) -> NSColor {
        let alpha = effectiveSelectionAlpha
        func channel(_ shift: UInt32) -> CGFloat {
            let target = CGFloat((effective >> shift) & 0xFF) / 255
            let base = CGFloat((background >> shift) & 0xFF) / 255
            return min(1, max(0, (target - (1 - alpha) * base) / alpha))
        }
        return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: alpha)
    }

    /// Text-selection highlight shared by ``PaletteTheme/selectionColor`` and live
    /// `TextView.selectionHighlightColor` when an app applies chrome in place.
    /// Line numbers use the text color, which is the Increase Contrast variant of this palette.
    public func withIncreasedContrast() -> ThemePalette {
        ThemePalette(
            id: id, name: name, isDark: isDark,
            background: background, text: text,
            gutterBackground: gutterBackground, gutterHairline: gutterHairline, lineNumber: text,
            selectedLineBackground: selectedLineBackground, selectedLinesLineNumber: text,
            selectedLinesGutterBackground: selectedLinesGutterBackground,
            invisibleCharacters: invisibleCharacters,
            pageGuideHairline: pageGuideHairline, pageGuideBackground: pageGuideBackground,
            markedTextBackground: markedTextBackground,
            comment: comment, constant: constant, type: type, function: function,
            keyword: keyword, number: number, property: property, string: string,
            variableBuiltin: variableBuiltin, punctuation: punctuation,
            diffPlus: diffPlus, diffMinus: diffMinus, diffDelta: diffDelta,
            markupHeading: markupHeading, markupQuote: markupQuote, markupRaw: markupRaw,
            markupLinkURL: markupLinkURL, markupLinkLabel: markupLinkLabel,
            selectionColor: selectionColor, highlights: highlights, languages: languages
        )
    }

    public static func selectionHighlightColor(isDark: Bool) -> NSColor {
        _ = isDark
        return NSColor(rgb: 0x3B82F6, alpha: 125 / 255)
    }
}
