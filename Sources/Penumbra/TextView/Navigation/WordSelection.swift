import Foundation

/// The word around a place in the text: what a double-click selects, what the occurrence commands look for
/// when nothing is selected, and what Toggle Case changes at a caret.
///
/// A word is a run of letters, digits and underscores, the same definition whole-word search uses, so an
/// identifier in snake_case is one word.
enum WordSelection {
    private enum Kind {
        case word
        case whitespace
        case symbol
        case lineBreak
    }

    /// The word `location` is in or next to; the one after it wins over the one before it.
    static func word(touching location: Int, in stringView: StringView) -> NSRange? {
        run(touching: location, in: stringView) { $0 == .word }
    }

    /// Like ``word(touching:in:)``, but where there is no word it returns the run of spaces or symbols
    /// instead. Nil only on an empty line.
    static func unit(touching location: Int, in stringView: StringView) -> NSRange? {
        word(touching: location, in: stringView) ?? run(touching: location, in: stringView) { $0 != .lineBreak }
    }

    private static func run(touching location: Int, in stringView: StringView, where matches: (Kind) -> Bool) -> NSRange? {
        let length = stringView.length
        let location = min(max(location, 0), length)
        // The run is almost always short. The window grows only while the run reaches past it.
        var reach = 128
        while true {
            let start = max(location - reach, 0)
            let end = min(location + reach, length)
            let text = Array((stringView.substring(in: NSRange(location: start, length: end - start)) ?? "").utf16)
            guard text.count == end - start,
                  let origin = [location, location - 1].first(where: { index in
                      index >= start && index < end && matches(kind(of: text, at: index - start))
                  }) else {
                return nil
            }
            let kind = kind(of: text, at: origin - start)
            var lower = origin - start
            var upper = lower + 1
            while lower > 0, self.kind(of: text, at: lower - 1) == kind { lower -= 1 }
            while upper < text.count, self.kind(of: text, at: upper) == kind { upper += 1 }
            if (lower > 0 || start == 0) && (upper < text.count || end == length) {
                return NSRange(location: start + lower, length: upper - lower)
            }
            reach *= 4
        }
    }

    private static func kind(of text: [UInt16], at index: Int) -> Kind {
        var index = index
        // A combining mark or a joiner belongs to the character it follows.
        while index > 0, WordCaretStops.isExtender(text[index]) { index -= 1 }
        if index > 0, UTF16.isTrailSurrogate(text[index]), UTF16.isLeadSurrogate(text[index - 1]) { index -= 1 }
        let unit = text[index]
        let scalar: Unicode.Scalar?
        if UTF16.isLeadSurrogate(unit), index + 1 < text.count, UTF16.isTrailSurrogate(text[index + 1]) {
            scalar = Unicode.Scalar(0x10000 + (UInt32(unit) - 0xD800) << 10 + (UInt32(text[index + 1]) - 0xDC00))
        } else {
            scalar = Unicode.Scalar(unit)
        }
        guard let scalar else {
            return .symbol
        }
        if scalar == "_" || CharacterSet.alphanumerics.contains(scalar) {
            return .word
        }
        if CharacterSet.newlines.contains(scalar) {
            return .lineBreak
        }
        return CharacterSet.whitespaces.contains(scalar) ? .whitespace : .symbol
    }
}
