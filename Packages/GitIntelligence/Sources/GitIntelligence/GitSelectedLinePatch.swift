import Foundation

/// Builds the zero-context patch that stages (or unstages) some of the lines of one change, for
/// `GitRepository.applyHunk`.
///
/// A change is the lines a diff removes followed by the lines it adds. What is in the **index**
/// decides what the patch replaces:
///
/// - **Stage** (`index ↔ working tree`): the index holds the removed lines. Staging a selection
///   keeps the removed lines that are *not* selected and puts the selected added lines after them.
/// - **Unstage** (`HEAD ↔ index`): the index holds the added lines. Unstaging a selection puts the
///   selected removed lines back and keeps the added lines that are *not* selected.
///
/// The patch is always forward (`reverse: false`) over the index region, trimmed to the lines that
/// really differ, so `applyHunk`'s checks (the blob id, the lines the index must hold) stay as they are.
public enum GitSelectedLinePatch {
    public enum Direction: Sendable {
        case stage
        case unstage
    }

    /// - Parameters:
    ///   - removed: the change's left lines, each with its own line break (the last may have none).
    ///   - added: the change's right lines, the same way.
    ///   - selectedRemoved: offsets into `removed`.
    ///   - selectedAdded: offsets into `added`.
    ///   - indexStart: the 0-based line where the index's lines of this change begin.
    ///   - regionEndsFile: the index's lines of this change are the end of the file.
    public static func patch(
        path: String,
        direction: Direction,
        removed: [String],
        added: [String],
        selectedRemoved: Set<Int>,
        selectedAdded: Set<Int>,
        indexStart: Int,
        regionEndsFile: Bool
    ) throws -> String {
        guard selectedRemoved.allSatisfy({ removed.indices.contains($0) }),
              selectedAdded.allSatisfy({ added.indices.contains($0) }) else {
            throw GitError.invalidRequest("The selection does not match this change. Refresh the diff and try again.")
        }
        guard !selectedRemoved.isEmpty || !selectedAdded.isEmpty else {
            throw GitError.invalidRequest("Select at least one changed line.")
        }
        let old: [String]
        let new: [String]
        switch direction {
        case .stage:
            old = removed
            new = removed.indices.filter { !selectedRemoved.contains($0) }.map { removed[$0] }
                + selectedAdded.sorted().map { added[$0] }
        case .unstage:
            old = added
            new = selectedRemoved.sorted().map { removed[$0] }
                + added.indices.filter { !selectedAdded.contains($0) }.map { added[$0] }
        }

        // A line with no line break can only end the file; anything glued behind it would join it.
        for (offset, line) in new.enumerated() where !line.hasSuffix("\n") {
            let isLast = offset == new.count - 1
            guard isLast, regionEndsFile else {
                throw GitError.invalidRequest("These lines cannot be staged one by one because of the missing line break at the end of the file. Stage the whole hunk.")
            }
        }

        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let oldLines = Array(old[prefix ..< old.count - suffix])
        let newLines = Array(new[prefix ..< new.count - suffix])
        guard !oldLines.isEmpty || !newLines.isEmpty else {
            throw GitError.invalidRequest("That selection changes nothing in the index.")
        }

        let start = indexStart + prefix
        let oldStart = oldLines.isEmpty ? start : start + 1
        let newStart = newLines.isEmpty ? start : start + 1
        let name = quoted("a/" + path)
        let newName = quoted("b/" + path)
        var result = "diff --git \(name) \(newName)\n--- \(name)\n+++ \(newName)\n"
        result += "@@ -\(oldStart),\(oldLines.count) +\(newStart),\(newLines.count) @@\n"
        for line in oldLines { result += "-" + terminated(line) }
        for line in newLines { result += "+" + terminated(line) }
        return result
    }

    private static func terminated(_ line: String) -> String {
        line.hasSuffix("\n") ? line : line + "\n\\ No newline at end of file\n"
    }

    /// A name as git writes it in a diff header: C-quoted, prefix inside the quotes, when it holds a
    /// quote, a backslash or a control character.
    static func quoted(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: { $0 == "\"" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }) else {
            return name
        }
        var text = ""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "\"": text += "\\\""
            case "\\": text += "\\\\"
            case "\t": text += "\\t"
            case "\n": text += "\\n"
            case "\r": text += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    text += "\\" + String(format: "%03o", scalar.value)
                } else {
                    text.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"" + text + "\""
    }
}
