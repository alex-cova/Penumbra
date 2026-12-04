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
        var text = ""
        for row in rows {
            let line = lineManager.line(atRow: row)
            text += (stringView.substring(in: NSRange(location: line.location, length: line.data.length)) ?? "") + lineEndings.symbol
        }
        EditorPasteboard.general.setString(text, isLineCopy: true)
        return true
    }

    func cutCaretLines() {
        guard copyCaretLines() else { return }
        deleteSelectedLines()
    }

    /// Inserts `string` (lines, each ending in a line break) at the start of every caret's line; each caret stays
    /// on the character it was on.
    func pasteLines(_ string: String) {
        let prepared = prepareTextForInsertion(string)
        let insertedLength = (prepared as NSString).length
        let rows = caretRows
        let starts = rows.map { lineManager.line(atRow: $0).location }
        let carets = selectedRanges.sorted { $0.location < $1.location }
        let primary = selection
        insertTextAtAllSelections(prepared, at: starts.map { NSRange(location: $0, length: 0) })
        // Each earlier line start that received text pushes the caret later in the document down by one paste.
        let moved = carets.map { caret -> NSRange in
            let before = starts.filter { $0 <= caret.location }.count
            return NSRange(location: caret.location + before * insertedLength, length: 0)
        }
        let primaryIndex = primary.flatMap { p in carets.firstIndex { $0.location == p.location } } ?? 0
        applySelectedRanges(MultiSelectionController.normalize(moved), primaryIndex: min(primaryIndex, moved.count - 1))
    }
}
