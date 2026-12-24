import AppKit

/// Copy and Cut with no selection take the whole line (IntelliJ, Zed, VS Code), and pasting text that was
/// copied that way inserts it as lines above the caret's line instead of at the caret.
extension TextInputView {
    /// True when there is at least one selection and every selection is an empty caret.
    var hasOnlyCarets: Bool {
        let ranges = selectedRanges
        return !ranges.isEmpty && ranges.allSatisfy { $0.length == 0 }
    }

    /// The distinct rows the carets are on, in document order.
    private var caretRows: [Int] {
        var rows: [Int] = []
        for range in selectedRanges.sorted(by: { $0.location < $1.location }) {
            guard let row = lineManager.linePosition(at: range.location)?.row else { continue }
            if rows.last != row { rows.append(row) }
        }
        return rows
    }

    /// Puts the caret lines on the clipboard, each with its line break, marked as a line copy.
    /// Returns false when there is nothing to copy.
    @discardableResult
    func copyCaretLines() -> Bool {
        let rows = caretRows
        guard !rows.isEmpty else { return false }
        let pieces = rows.map { row -> String in
            let start = lineManager.location(ofRow: row)
            let line = lineManager.lineInfo(atRow: lastRowOfCollapsedFold(at: row))
            return (stringView.substring(in: NSRange(location: start, length: line.location + line.length - start)) ?? "") + lineEndings.symbol
        }
        EditorPasteboard.general.setPieces(pieces, separator: "", isLineCopy: true)
        return true
    }

    func cutCaretLines() {
        guard copyCaretLines() else { return }
        deleteSelectedLines()
    }

    /// Inserts `string` (lines, each ending in a line break) at the start of every caret's line; each caret stays
    /// on the character it was on. With as many `pieces` as caret lines, each line gets its own piece.
    func pasteLines(_ string: String, pieces: [String]?) {
        let rows = caretRows
        let starts = rows.map { lineManager.location(ofRow: $0) }
        let texts = pieces.flatMap { $0.count == rows.count ? $0 : nil } ?? Array(repeating: string, count: rows.count)
        let prepared = texts.map(prepareTextForInsertion)
        let carets = selectedRanges
        let primaryIndex = multiSelectionController.primaryIndex
        guard replaceRangesAtAllSelections(zip(starts, prepared).map { (NSRange(location: $0, length: 0), $1) }) else { return }
        // Each line start at or before a caret that received text pushes it down by that text.
        let moved = carets.map { caret -> NSRange in
            let shift = zip(starts, prepared).reduce(0) { $1.0 <= caret.location ? $0 + $1.1.utf16.count : $0 }
            return NSRange(location: caret.location + shift, length: 0)
        }
        applySelectedRanges(moved, primaryIndex: primaryIndex)
    }
}
