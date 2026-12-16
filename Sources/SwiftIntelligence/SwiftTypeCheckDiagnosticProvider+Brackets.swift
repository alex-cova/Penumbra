import Foundation

/// Finding the end of a call from the bytes, for `SwiftTypeCheck`.
extension SwiftTypeCheck {
    /// The `)` matching the `(` at `open`. Nil for text this would have to lex to count brackets in:
    /// a comment, or a string with an interpolation, a multi-line or a raw delimiter.
    func closingParenthesis(from open: Int) -> Int? {
        var depth = 0
        var at = open
        let limit = min(bytes.count, open + 2_000)
        while at < limit {
            switch bytes[at] {
            case UInt8(ascii: "("):
                depth += 1
            case UInt8(ascii: ")"):
                depth -= 1
                if depth == 0 {
                    return at
                }
            case UInt8(ascii: "\""):
                guard let end = closingQuote(from: at, limit: limit) else {
                    return nil
                }
                at = end
            case UInt8(ascii: "#"):
                return nil
            case UInt8(ascii: "/"):
                // A comment, or what may open a regular expression.
                return nil
            default:
                break
            }
            at += 1
        }
        return nil
    }

    private func closingQuote(from open: Int, limit: Int) -> Int? {
        // `"""` opens a multi-line string; `""` followed by anything else is an empty one.
        if open + 2 < limit, bytes[open + 1] == UInt8(ascii: "\""), bytes[open + 2] == UInt8(ascii: "\"") {
            return nil
        }
        var at = open + 1
        while at < limit {
            switch bytes[at] {
            case UInt8(ascii: "\""):
                return at
            case UInt8(ascii: "\\"):
                if at + 1 < limit, bytes[at + 1] == UInt8(ascii: "(") {
                    return nil
                }
                at += 1
            case 0x0A:
                return nil
            default:
                break
            }
            at += 1
        }
        return nil
    }
}
