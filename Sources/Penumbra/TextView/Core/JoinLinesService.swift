import Foundation

/// Pure computation for "join lines" (⌃⇧J): merges a line with the one below it, collapsing
/// the line break and the next line's leading indentation into (usually) a single space.
/// Mirrors `MoveLinesService`'s shape — computes an edit, mutates nothing.
struct JoinLinesService {
    let stringView: StringView
    let lineManager: LineManager
    /// What starts a line comment in this language.
    var commentPrefix = "//"

    struct JoinOperation {
        /// The span to replace — from the end of the first line's trimmed content through the
        /// start of the second line's trimmed content.
        let range: NSRange
        /// What to insert in its place (`""` or `" "`).
        let replacement: String
        /// Where the caret should land afterwards (the join point).
        let caretLocation: Int
    }

    /// Joins the line at `row` with `row + 1`. Returns `nil` if `row` is the last line.
    func joinOperation(atRow row: Int) -> JoinOperation? {
        guard row >= 0, row + 1 < lineManager.lineCount else {
            return nil
        }
        let firstLine = lineManager.line(atRow: row)
        let secondLine = lineManager.line(atRow: row + 1)

        let firstContentRange = NSRange(location: firstLine.location, length: firstLine.data.length)
        let secondContentRange = NSRange(location: secondLine.location, length: secondLine.data.length)
        let firstContent = stringView.substring(in: firstContentRange) ?? ""
        let secondContent = stringView.substring(in: secondContentRange) ?? ""

        // Offsets are UTF-16 units, like every range in the buffer; a `Character` count comes out short
        // as soon as a line has an emoji or a combining accent, and the join would then delete text.
        let firstTrimmedLength = firstContent.utf16.count - trailingWhitespaceCount(firstContent)
        let joinStart = firstLine.location + firstTrimmedLength

        let secondLeading = leadingWhitespaceCount(secondContent)
        var joinEnd = secondLine.location + secondLeading

        let firstTrimmed = firstContent.utf16.prefix(firstTrimmedLength)
        var secondTrimmed = secondContent.utf16.dropFirst(secondLeading)

        // Two adjacent line comments: drop the second marker so the text reads as one comment. `///`, `//!`
        // and `##` are markers too.
        let marker = commentPrefix.utf16
        if let markerEnd = marker.last,
           firstTrimmed.drop(while: Self.isBlank).starts(with: marker), secondTrimmed.starts(with: marker) {
            let count = secondTrimmed.count
            secondTrimmed = secondTrimmed.dropFirst(marker.count)
                .drop { $0 == markerEnd || $0 == 0x21 }
                .drop(while: Self.isBlank)
            joinEnd += count - secondTrimmed.count
        }

        let replacement = separator(firstTrimmed: firstTrimmed, secondTrimmed: secondTrimmed)
        let range = NSRange(location: joinStart, length: max(0, joinEnd - joinStart))
        return JoinOperation(range: range, replacement: replacement, caretLocation: joinStart)
    }

    private func separator(firstTrimmed: Substring.UTF16View, secondTrimmed: Substring.UTF16View) -> String {
        guard let last = firstTrimmed.last, let first = secondTrimmed.first else {
            return ""
        }
        if "([{".utf16.contains(last) || ")]},;".utf16.contains(first) {
            return ""
        }
        return " "
    }

    /// The length of the blanks at the start of `string`. A blank is one UTF-16 unit.
    private func leadingWhitespaceCount(_ string: String) -> Int {
        string.utf16.prefix(while: Self.isBlank).count
    }

    private func trailingWhitespaceCount(_ string: String) -> Int {
        string.utf16.reversed().prefix(while: Self.isBlank).count
    }

    private static func isBlank(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09
    }
}
