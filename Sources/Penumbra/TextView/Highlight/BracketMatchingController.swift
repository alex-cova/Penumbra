import Foundation
@preconcurrency import AppKit

/// Finds and emphasizes matching bracket pairs at the caret.
final class BracketMatchingController {
    var stringView: StringView
    var characterPairs: [CharacterPair] = []
    var emphasisStyle: BracketPairEmphasis?
    weak var emphasisManager: EmphasisManager?

    private let searchLimit = 4096
    /// Whether the bracket at a document offset is code (not inside a string or comment). `nil` treats every
    /// bracket as code. When the bracket at the caret is code, its partner must be code too: the plain scan runs
    /// first and a second scan that skips non-code brackets runs only if the partner it found is not code.
    var isStructural: ((Int) -> Bool)?

    init(stringView: StringView) {
        self.stringView = stringView
    }

    func emphasizePairs(at location: Int) {
        guard let emphasisStyle, let emphasisManager else {
            return
        }
        emphasisManager.removeEmphases(for: EmphasisGroup.brackets)
        guard location > 0, location <= stringView.length else {
            return
        }
        guard let precedingCharacter = stringView.substring(in: NSRange(location: location - 1, length: 1)) else {
            return
        }
        for pair in characterPairs {
            if precedingCharacter == pair.leading {
                emphasizeForward(open: pair.leading, close: pair.trailing, caretLocation: location, style: emphasisStyle)
            } else if precedingCharacter == pair.trailing && location - 1 > 0 {
                emphasizeBackward(open: pair.leading, close: pair.trailing, caretLocation: location, style: emphasisStyle)
            }
        }
    }

    func clearEmphasis() {
        emphasisManager?.removeEmphases(for: EmphasisGroup.brackets)
    }
}

private extension BracketMatchingController {
    private func emphasizeForward(open: String, close: String, caretLocation: Int, style: BracketPairEmphasis) {
        let limit = min(caretLocation + searchLimit, stringView.length)
        guard let matchLocation = structuralMatch(sourceLocation: caretLocation - 1, close: close, open: open,
                                                  from: caretLocation, limit: limit, reverse: false) else {
            return
        }
        var emphases: [Emphasis] = [emphasis(for: matchLocation, style: style, flashOppositeOnly: style == .flash)]
        if style.emphasizesSourceBracket {
            emphases.append(emphasis(for: caretLocation - 1, style: style, flashOppositeOnly: false))
        }
        emphasisManager?.addEmphases(emphases, for: EmphasisGroup.brackets, color: emphasisColor(for: style))
    }

    private func emphasizeBackward(open: String, close: String, caretLocation: Int, style: BracketPairEmphasis) {
        let limit = max(caretLocation - 1 - searchLimit, 0)
        guard let matchLocation = structuralMatch(sourceLocation: caretLocation - 1, close: close, open: open,
                                                  from: caretLocation - 1, limit: limit, reverse: true) else {
            return
        }
        var emphases: [Emphasis] = [emphasis(for: matchLocation, style: style, flashOppositeOnly: style == .flash)]
        if style.emphasizesSourceBracket {
            emphases.append(emphasis(for: caretLocation - 1, style: style, flashOppositeOnly: false))
        }
        emphasisManager?.addEmphases(emphases, for: EmphasisGroup.brackets, color: emphasisColor(for: style))
    }

    private func emphasis(for location: Int, style: BracketPairEmphasis, flashOppositeOnly: Bool) -> Emphasis {
        let range = NSRange(location: location, length: 1)
        switch style {
        case .flash:
            return Emphasis(range: range, style: .standard, flash: flashOppositeOnly, inactive: false)
        case .bordered(let color):
            return Emphasis(range: range, style: .outline(color: color), flash: false, inactive: false)
        case .underline(let color):
            return Emphasis(range: range, style: .underline(color: color), flash: false, inactive: false)
        }
    }

    private func emphasisColor(for style: BracketPairEmphasis) -> NSColor {
        switch style {
        case .flash:
            return .systemYellow
        case .bordered(let color), .underline(let color):
            return color
        }
    }

    private func structuralMatch(sourceLocation: Int, close: String, open: String, from: Int, limit: Int, reverse: Bool) -> Int? {
        let plain = findClosingPair(close: close, open: open, from: from, limit: limit, reverse: reverse, counts: nil)
        guard let isStructural, isStructural(sourceLocation) else { return plain }
        if let plain, isStructural(plain) { return plain }
        return findClosingPair(close: close, open: open, from: from, limit: limit, reverse: reverse, counts: isStructural)
    }

    /// The partner of the bracket next to the caret. Forward, `from` is the first unit after the opener and the
    /// partner is the `close` that balances it; in reverse, `from` is the closer itself (not scanned) and the
    /// partner is the `open` that balances it. Brackets for which `counts` is false are ignored.
    private func findClosingPair(close: String, open: String, from: Int, limit: Int, reverse: Bool,
                                 counts: ((Int) -> Bool)?) -> Int? {
        var options: NSString.EnumerationOptions = .byComposedCharacterSequences
        if reverse {
            options.insert(.reverse)
        }
        let searchRange = reverse
            ? NSRange(location: limit, length: from - limit)
            : NSRange(location: from, length: limit - from)
        guard searchRange.length > 0 else {
            return nil
        }
        let nested = reverse ? close : open
        let target = reverse ? open : close
        var depth = 0
        var matchLocation: Int?
        stringView.enumerateSubstrings(in: searchRange, options: options) { substring, range, _, stop in
            guard substring == nested || substring == target else { return }
            if let counts, !counts(range.location) { return }
            if substring == nested {
                depth += 1
            } else if depth == 0 {
                matchLocation = range.location
                stop.pointee = true
            } else {
                depth -= 1
            }
        }
        return matchLocation
    }
}
