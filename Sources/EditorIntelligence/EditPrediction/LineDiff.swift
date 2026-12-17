import Foundation

/// A replacement of `length` UTF-16 units at `location` with `replacement`. Locations are in the
/// coordinates of the text the edit was computed against.
public struct PredictedEdit: Hashable, Sendable {
    public var location: Int
    public var length: Int
    public var replacement: String

    public init(location: Int, length: Int, replacement: String) {
        self.location = location
        self.length = length
        self.replacement = replacement
    }

    public var range: NSRange {
        NSRange(location: location, length: length)
    }

    public var isInsertion: Bool {
        length == 0
    }

    public var isDeletion: Bool {
        replacement.isEmpty
    }

    /// The same edit `offset` units further into the text.
    public func shifted(by offset: Int) -> Self {
        Self(location: location + offset, length: length, replacement: replacement)
    }
}

/// Line-based diffing for edit prediction: turns a model's rewrite of a region into the few
/// replacements that actually differ, and renders recent edits as unified diffs for the prompt.
///
/// Inputs are small (an editable region of a few dozen lines, one history event), so a plain
/// longest-common-subsequence table is fine; above `maxCells` it falls back to one hunk covering
/// everything between the common leading and trailing lines.
public enum LineDiff {
    public enum Operation: Equatable, Sendable {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    /// One run of changed lines: old lines `oldStart ..< oldStart + oldCount` become `newLines`.
    public struct Hunk: Equatable, Sendable {
        public var oldStart: Int
        public var oldCount: Int
        public var newLines: [String]
    }

    public static let maxCells = 160_000

    /// `text` split at each `\n`. Works on UTF-16 units: Swift's `split(separator: "\n")` would not
    /// split a `\r\n` (one `Character`). Callers that want Windows breaks handled pass text through
    /// ``LineBreaks/normalized(_:)`` first; otherwise each line keeps its trailing `\r`.
    public static func lines(_ text: String) -> [String] {
        var result: [String] = []
        var line: [UInt16] = []
        for unit in text.utf16 {
            if unit == 0x0A {
                result.append(String(decoding: line, as: UTF16.self))
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(unit)
            }
        }
        result.append(String(decoding: line, as: UTF16.self))
        return result
    }

    /// The line operations that turn `old` into `new`, in order.
    public static func operations(old: String, new: String) -> [Operation] {
        operations(oldLines: lines(old), newLines: lines(new))
    }

    public static func operations(oldLines: [String], newLines: [String]) -> [Operation] {
        var head = 0
        while head < oldLines.count, head < newLines.count, oldLines[head] == newLines[head] {
            head += 1
        }
        var tail = 0
        while tail < oldLines.count - head, tail < newLines.count - head,
              oldLines[oldLines.count - 1 - tail] == newLines[newLines.count - 1 - tail] {
            tail += 1
        }
        let oldMiddle = Array(oldLines[head ..< oldLines.count - tail])
        let newMiddle = Array(newLines[head ..< newLines.count - tail])
        var result = oldLines[..<head].map(Operation.equal)
        if oldMiddle.count * newMiddle.count > maxCells {
            result += oldMiddle.map(Operation.delete)
            result += newMiddle.map(Operation.insert)
        } else {
            result += lcsOperations(oldMiddle, newMiddle)
        }
        result += oldLines[(oldLines.count - tail)...].map(Operation.equal)
        return result
    }

    private static func lcsOperations(_ old: [String], _ new: [String]) -> [Operation] {
        let rows = old.count
        let columns = new.count
        if rows == 0 {
            return new.map(Operation.insert)
        }
        if columns == 0 {
            return old.map(Operation.delete)
        }
        // table[i][j] = LCS length of old[i...] and new[j...]
        var table = [[Int]](repeating: [Int](repeating: 0, count: columns + 1), count: rows + 1)
        for i in stride(from: rows - 1, through: 0, by: -1) {
            for j in stride(from: columns - 1, through: 0, by: -1) {
                table[i][j] = old[i] == new[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var result: [Operation] = []
        var i = 0
        var j = 0
        while i < rows, j < columns {
            if old[i] == new[j] {
                result.append(.equal(old[i]))
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                result.append(.delete(old[i]))
                i += 1
            } else {
                result.append(.insert(new[j]))
                j += 1
            }
        }
        result += old[i...].map(Operation.delete)
        result += new[j...].map(Operation.insert)
        return result
    }

    /// Groups `operations` into runs of changed lines.
    public static func hunks(_ operations: [Operation]) -> [Hunk] {
        var hunks: [Hunk] = []
        var oldLine = 0
        var open: Hunk?
        for operation in operations {
            switch operation {
            case .equal:
                if let hunk = open {
                    hunks.append(hunk)
                    open = nil
                }
                oldLine += 1
            case .delete:
                if open == nil {
                    open = Hunk(oldStart: oldLine, oldCount: 0, newLines: [])
                }
                open?.oldCount += 1
                oldLine += 1
            case let .insert(line):
                if open == nil {
                    open = Hunk(oldStart: oldLine, oldCount: 0, newLines: [])
                }
                open?.newLines.append(line)
            }
        }
        if let hunk = open {
            hunks.append(hunk)
        }
        return hunks
    }

    /// The smallest replacements that turn `old` into `new`, in `old`'s UTF-16 coordinates plus
    /// `baseOffset`, ordered by location. Each changed run of lines becomes one edit, trimmed to the
    /// characters that differ, so a completion of the current line comes out as a pure insertion.
    ///
    /// Both texts should use `\n` breaks (see ``LineBreaks``); a `\r` is kept as part of its line,
    /// so offsets stay right, but an edit may then touch it.
    public static func edits(from old: String, to new: String, baseOffset: Int = 0) -> [PredictedEdit] {
        guard old != new else {
            return []
        }
        let oldLines = lines(old)
        let newLines = lines(new)
        var lineStarts: [Int] = []
        lineStarts.reserveCapacity(oldLines.count + 1)
        var offset = 0
        for line in oldLines {
            lineStarts.append(offset)
            offset += line.utf16.count + 1
        }
        let oldLength = old.utf16.count
        let oldNSString = old as NSString
        var edits: [PredictedEdit] = []
        for hunk in hunks(operations(oldLines: oldLines, newLines: newLines)) {
            let joinedNew = hunk.newLines.joined(separator: "\n")
            var location: Int
            var length: Int
            var replacement: String
            if hunk.oldCount == 0 {
                // Insert whole lines before old line `oldStart`, or after the last line.
                if hunk.oldStart < oldLines.count {
                    location = lineStarts[hunk.oldStart]
                    replacement = joinedNew + "\n"
                } else {
                    location = oldLength
                    replacement = "\n" + joinedNew
                }
                length = 0
            } else {
                let start = lineStarts[hunk.oldStart]
                let lastLine = hunk.oldStart + hunk.oldCount - 1
                let end = lineStarts[lastLine] + oldLines[lastLine].utf16.count
                if hunk.newLines.isEmpty {
                    // Delete whole lines with one of their line breaks.
                    if end < oldLength {
                        location = start
                        length = end + 1 - start
                    } else if start > 0 {
                        location = start - 1
                        length = end - start + 1
                    } else {
                        location = start
                        length = end - start
                    }
                    replacement = ""
                } else {
                    location = start
                    length = end - start
                    replacement = joinedNew
                }
            }
            let trimmed = trim(
                old: oldNSString.substring(with: NSRange(location: location, length: length)),
                new: replacement
            )
            location += trimmed.prefixUTF16
            length = trimmed.old.utf16.count
            replacement = trimmed.new
            if length > 0 || !replacement.isEmpty {
                edits.append(PredictedEdit(location: baseOffset + location, length: length, replacement: replacement))
            }
        }
        return edits
    }

    /// `old` and `new` without their common leading and trailing characters, and how many UTF-16
    /// units were dropped from the front. Works on whole characters so it never splits a surrogate
    /// pair or a combining sequence.
    public static func trim(old: String, new: String) -> (old: String, new: String, prefixUTF16: Int) {
        var oldChars = Substring(old)
        var newChars = Substring(new)
        var prefixUTF16 = 0
        while let first = oldChars.first, first == newChars.first {
            prefixUTF16 += first.utf16.count
            oldChars = oldChars.dropFirst()
            newChars = newChars.dropFirst()
        }
        while let last = oldChars.last, last == newChars.last {
            oldChars = oldChars.dropLast()
            newChars = newChars.dropLast()
        }
        return (String(oldChars), String(newChars), prefixUTF16)
    }

    /// A unified diff of `old` → `new` with every line shown (callers pass small regions), with
    /// `\n` line breaks whatever the input used.
    public static func unifiedDiff(old: String, new: String, path: String) -> String {
        var text = "--- a/\(path)\n+++ b/\(path)\n@@ @@\n"
        for operation in operations(old: LineBreaks.normalized(old), new: LineBreaks.normalized(new)) {
            switch operation {
            case let .equal(line):
                text += " \(line)\n"
            case let .delete(line):
                text += "-\(line)\n"
            case let .insert(line):
                text += "+\(line)\n"
            }
        }
        return text
    }

    /// How many lines the edits touch: removed lines plus inserted lines.
    public static func changedLineCount(old: String, new: String) -> Int {
        operations(old: old, new: new).reduce(0) { count, operation in
            if case .equal = operation {
                return count
            }
            return count + 1
        }
    }
}
