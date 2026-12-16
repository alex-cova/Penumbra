import Foundation

/// The JSON form of a ``ThemePalette``: one theme per file, colours as `"#RRGGBB"` strings.
///
/// `id`, `name`, `isDark`, `background`, `text` and the syntax colours (`comment`, `constant`, `type`,
/// `function`, `keyword`, `number`, `property`, `string`, `variableBuiltin`) are required. Every
/// other key is optional and derived from those when absent (``ThemePalette/Defaults``), and unknown
/// keys are ignored. Encoding writes only the values that differ from the derived ones.
extension ThemePalette: Codable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, isDark
        case background, text
        case gutterBackground, gutterHairline, lineNumber
        case selectedLineBackground, selectedLinesLineNumber, selectedLinesGutterBackground
        case invisibleCharacters, pageGuideHairline, pageGuideBackground, markedTextBackground
        case comment, constant, type, function, keyword, number, property, string, variableBuiltin
        case punctuation, diffPlus, diffMinus, diffDelta
        case markupHeading, markupQuote, markupRaw, markupLinkURL, markupLinkLabel
        case selectionColor, highlights, languages
    }

    /// The values of the optional keys, worked out from the required ones.
    struct Defaults {
        let gutterBackground, gutterHairline, lineNumber: UInt32
        let selectedLineBackground, selectedLinesLineNumber, selectedLinesGutterBackground: UInt32
        let invisibleCharacters, pageGuideHairline, markedTextBackground, punctuation: UInt32
        let diffPlus: UInt32 = 0x227D34
        let diffMinus: UInt32 = 0xC41E3A
        let diffDelta: UInt32 = 0xB36B00

        init(isDark: Bool, background: UInt32, text: UInt32, comment: UInt32) {
            gutterBackground = background
            gutterHairline = comment
            lineNumber = comment
            selectedLineBackground = Self.blend(text, over: background, alpha: 0.07)
            selectedLinesLineNumber = text
            selectedLinesGutterBackground = background
            invisibleCharacters = comment
            pageGuideHairline = comment
            markedTextBackground = isDark ? 0x5C4B00 : 0xFFE08A
            punctuation = comment
        }

        private static func blend(_ color: UInt32, over base: UInt32, alpha: Double) -> UInt32 {
            [16, 8, 0].reduce(UInt32(0)) { result, shift in
                let top = Double((color >> shift) & 0xFF)
                let bottom = Double((base >> shift) & 0xFF)
                return result | UInt32((top * alpha + bottom * (1 - alpha)).rounded()) << shift
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)

        func color(_ key: CodingKeys) throws -> UInt32 {
            let string = try values.decode(String.self, forKey: key)
            guard let color = Self.color(fromHex: string) else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: values, debugDescription: "\"\(string)\" is not a #RRGGBB colour"
                )
            }
            return color
        }
        func optional(_ key: CodingKeys) throws -> UInt32? {
            values.contains(key) ? try color(key) : nil
        }

        let id = try values.decode(String.self, forKey: .id)
        guard !id.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "id is empty")
        }
        let isDark = try values.decode(Bool.self, forKey: .isDark)
        let background = try color(.background)
        let text = try color(.text)
        let comment = try color(.comment)
        let defaults = Defaults(isDark: isDark, background: background, text: text, comment: comment)
        let selectedLineBackground = try optional(.selectedLineBackground) ?? defaults.selectedLineBackground

        self.init(
            id: id,
            name: try values.decode(String.self, forKey: .name),
            isDark: isDark,
            background: background,
            text: text,
            gutterBackground: try optional(.gutterBackground) ?? defaults.gutterBackground,
            gutterHairline: try optional(.gutterHairline) ?? defaults.gutterHairline,
            lineNumber: try optional(.lineNumber) ?? defaults.lineNumber,
            selectedLineBackground: selectedLineBackground,
            selectedLinesLineNumber: try optional(.selectedLinesLineNumber) ?? defaults.selectedLinesLineNumber,
            selectedLinesGutterBackground: try optional(.selectedLinesGutterBackground)
                ?? defaults.selectedLinesGutterBackground,
            invisibleCharacters: try optional(.invisibleCharacters) ?? defaults.invisibleCharacters,
            pageGuideHairline: try optional(.pageGuideHairline) ?? defaults.pageGuideHairline,
            pageGuideBackground: try optional(.pageGuideBackground) ?? selectedLineBackground,
            markedTextBackground: try optional(.markedTextBackground) ?? defaults.markedTextBackground,
            comment: comment,
            constant: try color(.constant),
            type: try color(.type),
            function: try color(.function),
            keyword: try color(.keyword),
            number: try color(.number),
            property: try color(.property),
            string: try color(.string),
            variableBuiltin: try color(.variableBuiltin),
            punctuation: try optional(.punctuation) ?? defaults.punctuation,
            diffPlus: try optional(.diffPlus) ?? defaults.diffPlus,
            diffMinus: try optional(.diffMinus) ?? defaults.diffMinus,
            diffDelta: try optional(.diffDelta) ?? defaults.diffDelta,
            markupHeading: try optional(.markupHeading),
            markupQuote: try optional(.markupQuote),
            markupRaw: try optional(.markupRaw),
            markupLinkURL: try optional(.markupLinkURL),
            markupLinkLabel: try optional(.markupLinkLabel),
            selectionColor: try optional(.selectionColor),
            highlights: try values.decodeIfPresent([String: ThemeHighlightStyle].self, forKey: .highlights) ?? [:],
            languages: try values.decodeIfPresent([String: LanguageStyles].self, forKey: .languages) ?? [:]
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        let defaults = Defaults(isDark: isDark, background: background, text: text, comment: comment)

        func write(_ color: UInt32?, _ key: CodingKeys, unless derived: UInt32? = nil) throws {
            guard let color, color != derived else { return }
            try values.encode(Self.hex(color), forKey: key)
        }

        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(isDark, forKey: .isDark)
        try write(background, .background)
        try write(text, .text)
        try write(gutterBackground, .gutterBackground, unless: defaults.gutterBackground)
        try write(gutterHairline, .gutterHairline, unless: defaults.gutterHairline)
        try write(lineNumber, .lineNumber, unless: defaults.lineNumber)
        try write(selectedLineBackground, .selectedLineBackground, unless: defaults.selectedLineBackground)
        try write(selectedLinesLineNumber, .selectedLinesLineNumber, unless: defaults.selectedLinesLineNumber)
        try write(selectedLinesGutterBackground, .selectedLinesGutterBackground,
                  unless: defaults.selectedLinesGutterBackground)
        try write(invisibleCharacters, .invisibleCharacters, unless: defaults.invisibleCharacters)
        try write(pageGuideHairline, .pageGuideHairline, unless: defaults.pageGuideHairline)
        try write(pageGuideBackground, .pageGuideBackground, unless: selectedLineBackground)
        try write(markedTextBackground, .markedTextBackground, unless: defaults.markedTextBackground)
        try write(comment, .comment)
        try write(constant, .constant)
        try write(type, .type)
        try write(function, .function)
        try write(keyword, .keyword)
        try write(number, .number)
        try write(property, .property)
        try write(string, .string)
        try write(variableBuiltin, .variableBuiltin)
        try write(punctuation, .punctuation, unless: defaults.punctuation)
        try write(diffPlus, .diffPlus, unless: defaults.diffPlus)
        try write(diffMinus, .diffMinus, unless: defaults.diffMinus)
        try write(diffDelta, .diffDelta, unless: defaults.diffDelta)
        try write(markupHeading, .markupHeading)
        try write(markupQuote, .markupQuote)
        try write(markupRaw, .markupRaw)
        try write(markupLinkURL, .markupLinkURL)
        try write(markupLinkLabel, .markupLinkLabel)
        try write(selectionColor, .selectionColor)
        if !highlights.isEmpty { try values.encode(highlights, forKey: .highlights) }
        if !languages.isEmpty { try values.encode(languages, forKey: .languages) }
    }

    static func color(fromHex string: String) -> UInt32? {
        guard string.count == 7, string.first == "#" else { return nil }
        let digits = string.dropFirst()
        guard digits.allSatisfy(\.isHexDigit) else { return nil }
        return UInt32(digits, radix: 16)
    }

    static func hex(_ color: UInt32) -> String {
        String(format: "#%06X", color & 0xFFFFFF)
    }
}
