import Foundation

public struct ThemeHighlightStyle: Codable, Equatable, Sendable {
    public enum Trait: String, Codable, Sendable { case bold, italic }
    public enum Effect: String, Codable, Sendable { case underline, dotted, wavy, strikethrough }
    public let background: String?
    public let effect: Effect?
    public let effectColor: String?
    public let foreground: String?
    public let fontTraits: [Trait]?

    public init(foreground: String? = nil, fontTraits: [Trait]? = nil,
                background: String? = nil, effect: Effect? = nil, effectColor: String? = nil) {
        self.background = background
        self.effect = effect
        self.effectColor = effectColor
        self.foreground = foreground
        self.fontTraits = fontTraits
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        foreground = try values.decodeIfPresent(String.self, forKey: .foreground)
        background = try values.decodeIfPresent(String.self, forKey: .background)
        effect = try values.decodeIfPresent(Effect.self, forKey: .effect)
        effectColor = try values.decodeIfPresent(String.self, forKey: .effectColor)
        for key in [CodingKeys.foreground, .background, .effectColor] {
            guard let color = try values.decodeIfPresent(String.self, forKey: key),
                  ThemePalette.color(fromHex: color) == nil else { continue }
            throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Expected #RRGGBB")
        }
        fontTraits = try values.decodeIfPresent([Trait].self, forKey: .fontTraits)
    }
}

public struct LanguageStyles: Codable, Equatable, Sendable {
    public let highlights: [String: ThemeHighlightStyle]

    public init(highlights: [String: ThemeHighlightStyle]) {
        self.highlights = highlights
    }
}
