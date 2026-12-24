import Foundation

/// Turns a formatted copy of a text into the smallest edits that produce it.
package enum MinimalTextEdits {
    /// The edits that make lines `lines` (0-based, inclusive) of `old` read as `newLines`, leaving every other line as
    /// it is. As many lines as before are edited one by one, trimmed to what differs; a different number (a long line
    /// was wrapped) is one edit over the whole range.
    package static func edits(replacingLines lines: ClosedRange<Int>, of old: String, with newLines: [String]) -> [TextEdit] {
        let oldLines = old.components(separatedBy: "\n")
        guard lines.lowerBound >= 0, lines.upperBound < oldLines.count else {
            return []
        }
        let starts = lineStarts(oldLines)
        if newLines.count == lines.count {
            var edits: [TextEdit] = []
            for (position, index) in lines.enumerated() where oldLines[index] != newLines[position] {
                edits.append(trimmedEdit(line: index, start: starts[index], from: oldLines[index], to: newLines[position]))
            }
            return edits
        }
        let first = lines.lowerBound
        let last = lines.upperBound
        let replacement = newLines.joined(separator: "\n")
        guard replacement != oldLines[first...last].joined(separator: "\n") else {
            return []
        }
        return [TextEdit(
            range: TextRange(
                start: TextPosition(line: first, column: 0, utf16Offset: starts[first]),
                end: TextPosition(line: last, column: oldLines[last].utf16.count, utf16Offset: starts[last] + oldLines[last].utf16.count)
            ),
            replacement: replacement
        )]
    }

    /// - Parameter lines: when set, only these (0-based, inclusive) original lines may change. This
    ///   needs `new` to have as many lines as `old`; otherwise nothing is returned.
    ///
    /// With equal line counts each changed line becomes its own edit, trimmed to the characters
    /// that differ, so a caret inside a re-indented line moves with its text instead of being
    /// thrown to the start of the line. Otherwise (blank lines were cut) one edit covers the
    /// changed block of lines.
    package static func edits(from old: String, to new: String, lines: ClosedRange<Int>? = nil) -> [TextEdit] {
        guard old != new else {
            return []
        }
        let oldLines = old.components(separatedBy: "\n")
        let newLines = new.components(separatedBy: "\n")
        let starts = lineStarts(oldLines)

        if oldLines.count == newLines.count {
            var edits: [TextEdit] = []
            for index in oldLines.indices where oldLines[index] != newLines[index] {
                if let lines, !lines.contains(index) { continue }
                edits.append(trimmedEdit(line: index, start: starts[index], from: oldLines[index], to: newLines[index]))
            }
            return edits
        }
        guard lines == nil else {
            return []
        }

        var prefix = 0
        while prefix < oldLines.count, prefix < newLines.count, oldLines[prefix] == newLines[prefix] { prefix += 1 }
        // Keep the last shared line in the block, so the block always starts at a line that exists
        // (adding a final newline shares every old line with the new text).
        prefix = min(prefix, oldLines.count - 1, newLines.count - 1)
        var suffix = 0
        while suffix < oldLines.count - prefix, suffix < newLines.count - prefix,
              oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] { suffix += 1 }
        let oldEnd = oldLines.count - suffix
        let newEnd = newLines.count - suffix
        let startOffset = starts[prefix]
        let start = TextPosition(line: prefix, column: 0, utf16Offset: startOffset)
        let end: TextPosition
        if oldEnd < oldLines.count {
            end = TextPosition(line: oldEnd, column: 0, utf16Offset: starts[oldEnd])
        } else {
            let last = oldLines.count - 1
            end = TextPosition(line: last, column: oldLines[last].utf16.count, utf16Offset: starts[last] + oldLines[last].utf16.count)
        }
        var replacement = ""
        if newEnd > prefix {
            replacement = newLines[prefix..<newEnd].joined(separator: "\n") + (newEnd < newLines.count ? "\n" : "")
        }
        return [TextEdit(range: TextRange(start: start, end: end), replacement: replacement)]
    }

    /// The UTF-16 offset of every line's first character.
    private static func lineStarts(_ lines: [String]) -> [Int] {
        var starts: [Int] = []
        var offset = 0
        for line in lines {
            starts.append(offset)
            offset += line.utf16.count + 1
        }
        return starts
    }

    /// One line's edit, without the characters its old and new text share at either end.
    private static func trimmedEdit(line: Int, start: Int, from old: String, to new: String) -> TextEdit {
        let a = Array(old.utf16), b = Array(new.utf16)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        return TextEdit(
            range: TextRange(
                start: TextPosition(line: line, column: prefix, utf16Offset: start + prefix),
                end: TextPosition(line: line, column: a.count - suffix, utf16Offset: start + a.count - suffix)
            ),
            replacement: String(decoding: b[prefix..<(b.count - suffix)], as: UTF16.self)
        )
    }
}
