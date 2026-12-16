import AppKit

/// Only themes with decorations need to inspect visible Core Text runs.
struct TokenDecoration: Hashable {
    static let key = NSAttributedString.Key("Penumbra.tokenDecoration")
    let background: NSColor?
    let effect: ThemeHighlightStyle.Effect?
    let color: NSColor

    static func fragments(for fragment: LineFragment) -> [HighlightedRangeFragment] {
        var tokens: [HighlightedRangeFragment] = []
        for run in CTLineGetGlyphRuns(fragment.line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let token = attributes[key.rawValue] as? TokenDecoration else { continue }
            let span = CTRunGetStringRange(run)
            let range = NSRange(location: span.location + fragment.typesetterOrigin, length: span.length)
            guard let visible = range.intersection(fragment.visibleRange), visible.length > 0 else { continue }
            if let background = token.background {
                tokens.append(HighlightedRangeFragment(range: visible, containsStart: true, containsEnd: true,
                                                       color: background, cornerRadius: 0))
            }
            guard let effect = token.effect else { continue }
            let style: HighlightStyle = effect == .wavy ? .squiggle(color: token.color) : .underline(color: token.color)
            tokens.append(HighlightedRangeFragment(range: visible, containsStart: true, containsEnd: true,
                                                   color: token.color, cornerRadius: 0, style: style, tokenEffect: effect))
        }
        return tokens
    }

    static func insert(_ tokens: [HighlightedRangeFragment], into highlights: inout [HighlightedRangeFragment]) {
        guard !tokens.isEmpty else { return }
        guard !highlights.isEmpty else {
            highlights = tokens
            return
        }
        // Diagnostic ranges can change without a new CTLine.
        let visible = tokens.filter { token in
            guard let effect = token.tokenEffect, effect != .strikethrough else { return true }
            return !highlights.contains {
                switch $0.style {
                case .underline, .squiggle: return NSIntersectionRange($0.range, token.range).length > 0
                default: return false
                }
            }
        }
        highlights.insert(contentsOf: visible, at: 0)
    }
}
