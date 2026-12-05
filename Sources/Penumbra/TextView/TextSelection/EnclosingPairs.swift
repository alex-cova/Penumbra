import Foundation

/// Finds the brackets and quotes around a selection, for "Select Inside" and "Unwrap".
///
/// Like ``BracketNavigation`` it reads a bounded window around the selection, so cost never depends on document
/// size. `isStructural` says whether a bracket at a document offset is code (not inside a string or comment).
/// Quotes pair up within the selection's line, honouring backslash escapes.
enum EnclosingPairs {
    struct Pair: Equatable {
        /// Document offsets of the opening and closing delimiter (one UTF-16 unit each).
        var open: Int
        var close: Int
        var full: NSRange { NSRange(location: open, length: close - open + 1) }
        var contents: NSRange { NSRange(location: open + 1, length: close - open - 1) }
    }

    static let searchLimit = 4096
    private static let brackets: [(open: unichar, close: unichar)] = [(0x28, 0x29), (0x5B, 0x5D), (0x7B, 0x7D)]
    private static let quotes: Set<unichar> = [0x22, 0x27, 0x60]

    /// Pairs that enclose `selection` (the delimiters lie outside it, or it is exactly a pair's full range),
    /// innermost first.
    static func pairs(around selection: NSRange, documentLength: Int,
                      isStructural: (Int) -> Bool = { _ in true },
                      substring: (NSRange) -> String?) -> [Pair] {
        let start = max(0, selection.location - searchLimit)
        let end = min(documentLength, selection.upperBound + searchLimit)
        guard end >= start, let window = substring(NSRange(location: start, length: end - start)) else { return [] }
        return pairs(around: selection, in: window as NSString, windowStart: start, isStructural: isStructural)
    }

    static func pairs(around selection: NSRange, in text: NSString, windowStart: Int,
                      isStructural: (Int) -> Bool = { _ in true }) -> [Pair] {
        let location = selection.location - windowStart
        let upper = selection.upperBound - windowStart
        guard location >= 0, upper <= text.length else { return [] }
        func counts(_ index: Int) -> Bool { isStructural(windowStart + index) }
        var result: [Pair] = []

        // Brackets: walk backward over balanced groups; every unmatched opener encloses the selection.
        var stack: [unichar] = []
        var index = location - 1
        while index >= 0, result.count < 16 {
            defer { index -= 1 }
            let unit = text.character(at: index)
            guard counts(index) else { continue }
            if brackets.contains(where: { $0.close == unit }) {
                stack.append(unit)
            } else if let kind = brackets.first(where: { $0.open == unit }) {
                if stack.isEmpty {
                    if let close = closing(for: kind, from: upper, in: text, counts: counts) {
                        result.append(Pair(open: windowStart + index, close: windowStart + close))
                    }
                } else {
                    stack.removeLast()
                }
            }
        }

        // A selection that is exactly a bracket pair (delimiters included).
        if upper - location >= 2, let kind = brackets.first(where: { $0.open == text.character(at: location) }),
           counts(location), closing(for: kind, from: location + 1, in: text, counts: counts) == upper - 1 {
            result.append(Pair(open: windowStart + location, close: windowStart + upper - 1))
        }

        // Quotes on the selection's line.
        let lineRange = text.lineRange(for: NSRange(location: min(location, text.length), length: 0))
        var openQuote: (unit: unichar, index: Int)?
        var i = lineRange.location
        while i < NSMaxRange(lineRange) {
            let unit = text.character(at: i)
            if unit == 0x5C { i += 2; continue } // backslash escapes the next unit
            if let current = openQuote {
                if unit == current.unit {
                    if current.index < location, upper <= i {
                        result.append(Pair(open: windowStart + current.index, close: windowStart + i))
                    } else if current.index == location, i == upper - 1 {
                        result.append(Pair(open: windowStart + current.index, close: windowStart + i)) // selection is the full pair
                    }
                    openQuote = nil
                }
            } else if quotes.contains(unit) {
                openQuote = (unit, i)
            }
            i += 1
        }
        return result.sorted { $0.full.length < $1.full.length }
    }

    private static func closing(for kind: (open: unichar, close: unichar), from start: Int,
                                in text: NSString, counts: (Int) -> Bool) -> Int? {
        var depth = 0
        var index = start
        while index < text.length {
            let unit = text.character(at: index)
            if (unit == kind.open || unit == kind.close), counts(index) {
                if unit == kind.open {
                    depth += 1
                } else if depth == 0 {
                    return index
                } else {
                    depth -= 1
                }
            }
            index += 1
        }
        return nil
    }

    /// The next larger selection around `selection`: the contents of the innermost pair, then that pair with its
    /// delimiters, then the next pair out. `nil` when nothing encloses it.
    static func enlarged(_ selection: NSRange, pairs: [Pair]) -> NSRange? {
        for pair in pairs {
            for candidate in [pair.contents, pair.full] where candidate != selection && contains(candidate, selection) {
                return candidate
            }
        }
        return nil
    }

    /// The innermost pair to unwrap: one that has `selection` strictly inside, or is exactly `selection`.
    static func unwrapTarget(for selection: NSRange, pairs: [Pair]) -> Pair? {
        pairs.first { contains($0.contents, selection) || $0.full == selection }
    }

    private static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        inner.location >= outer.location && inner.upperBound <= outer.upperBound
    }
}
