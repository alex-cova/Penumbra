import Foundation

/// Commands that edit whole lines (indent, outdent, comment, move) through one path: the edits are one
/// undo step, a host can refuse them, and every selection keeps its text, its direction and its place
/// in the set.
extension TextInputView {
    struct LineEdit: Equatable {
        var range: NSRange
        var text: String

        var lengthChange: Int { text.utf16.count - range.length }
    }

    /// Where positions in the text before some edits are after them.
    struct EditedPositions {
        private let edits: [LineEdit]
        /// The total length change of the edits before each index.
        private let shifts: [Int]

        /// - Parameter edits: Sorted by location, not overlapping.
        init(_ edits: [LineEdit]) {
            self.edits = edits
            var shift = 0
            shifts = [0] + edits.map { edit in
                shift += edit.lengthChange
                return shift
            }
        }

        /// A position moves with the text after it; one inside replaced text goes to where that text was.
        subscript(position: Int) -> Int {
            var low = 0
            var high = edits.count
            while low < high {
                let middle = (low + high) / 2
                if edits[middle].range.upperBound <= position { low = middle + 1 } else { high = middle }
            }
            if low < edits.count, edits[low].range.location < position {
                return edits[low].range.location + shifts[low]
            }
            return position + shifts[low]
        }

        subscript(range: NSRange) -> NSRange {
            let start = self[range.location]
            return NSRange(location: start, length: max(self[range.upperBound] - start, 0))
        }
    }

    /// Applies `edits` as one undo step.
    /// - Parameters:
    ///   - edits: Not overlapping, in any order, with ranges in the text as it is now.
    ///   - selections: The selections afterwards, one for each current one. By default each follows its text.
    /// - Returns: False when there was nothing to do or the host refused, and nothing changed.
    @discardableResult
    func applyLineEdits(_ edits: [LineEdit], actionName: String, selections: [NSRange]? = nil) -> Bool {
        let current = multiSelectionController.current
        // At one location, text is removed before other text is inserted in front of it.
        let ordered = edits.sorted { ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length) }
        let applied = ordered.count > Self.maximumSeparateLineEdits ? joiningNearbyEdits(ordered) : ordered
        guard !edits.isEmpty, !current.ranges.isEmpty,
              applied.allSatisfy({ shouldChangeText(in: $0.range, replacementText: $0.text) }) else {
            return false
        }
        let newSelections = selections ?? {
            let positions = EditedPositions(ordered)
            return current.ranges.map { positions[$0] }
        }()
        timedUndoManager.beginIsolatedUndoGrouping()
        let coalescing = beginCoalescedUndo(restore: current.ranges, primaryIndex: current.primaryIndex)
        for edit in applied.reversed() {
            replaceText(in: edit.range,
                        with: edit.text,
                        selectedRangesAfterUndo: current.ranges,
                        primaryIndexAfterUndo: current.primaryIndex,
                        undoActionName: actionName,
                        updateSelection: false)
        }
        endCoalescedUndo(started: coalescing)
        timedUndoManager.endUndoGrouping()
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        applySelectedRanges(newSelections,
                            reversed: newSelections.count == current.ranges.count ? current.reversed : nil,
                            primaryIndex: current.primaryIndex)
        setNeedsLayout()
        delegate?.textInputViewDidChange(self)
        return true
    }

    /// Editing each line on its own keeps the folds, breakpoints and other markers inside a block, at a cost for
    /// every line. Past this many (an indented 20,000-line selection took seconds) the block is replaced at once.
    private static let maximumSeparateLineEdits = 500

    /// Turns edits that are close together into one that also rewrites the text between them.
    /// - Parameter edits: Sorted by location, not overlapping.
    private func joiningNearbyEdits(_ edits: [LineEdit]) -> [LineEdit] {
        let nearby = 4_096
        var joined: [LineEdit] = []
        var index = 0
        while index < edits.count {
            var last = index
            while last + 1 < edits.count, edits[last + 1].range.location - edits[last].range.upperBound <= nearby { last += 1 }
            var text = ""
            for edit in index ... last {
                text += edits[edit].text
                if edit < last {
                    let end = edits[edit].range.upperBound
                    text += stringView.substring(in: NSRange(location: end, length: edits[edit + 1].range.location - end)) ?? ""
                }
            }
            let start = edits[index].range.location
            joined.append(LineEdit(range: NSRange(location: start, length: edits[last].range.upperBound - start), text: text))
            index = last + 1
        }
        return joined
    }

    // MARK: - Rows

    /// The rows `ranges` touch, as runs of consecutive rows. A selection that ends at the start of a line
    /// does not touch that line.
    /// - Parameter includingCollapsedFolds: Whether a run that ends with the header of a collapsed fold also
    ///   takes the lines hidden below it: they look like one line, and moving, copying or deleting only
    ///   the header would tear it off its body.
    func contiguousRowGroups(in ranges: [NSRange], includingCollapsedFolds: Bool = false) -> [ClosedRange<Int>] {
        let lastRow = max(lineManager.lineCount - 1, 0)
        let touched = ranges.map { range -> ClosedRange<Int> in
            let first = lineManager.row(containingCharacterAt: range.location) ?? lastRow
            let last = range.length > 0 ? lineManager.row(containingCharacterAt: range.upperBound - 1) ?? lastRow : first
            return first ... max(includingCollapsedFolds ? lastRowOfCollapsedFold(at: last) : last, first)
        }
        var groups: [ClosedRange<Int>] = []
        for rows in touched.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = groups.last, rows.lowerBound <= last.upperBound + 1 {
                groups[groups.count - 1] = last.lowerBound ... max(last.upperBound, rows.upperBound)
            } else {
                groups.append(rows)
            }
        }
        return groups
    }

    /// The last row hidden by the collapsed fold whose header is `row`, or `row` itself.
    func lastRowOfCollapsedFold(at row: Int) -> Int {
        // Not the fold's own row range: right after an edit it can still be waiting for the next fold scan.
        var last = row
        while last + 1 < lineManager.lineCount, foldingModel.isLineHidden(lineManager.lineID(atRow: last + 1)) {
            last += 1
        }
        return last
    }

    // MARK: - Indent and outdent

    func shiftLeft() {
        shiftSelectedLines { indentController.outdentEdit(atRow: $0) }
    }

    func shiftRight() {
        shiftSelectedLines { indentController.indentEdit(atRow: $0) }
    }

    /// Tab at carets, or with selections inside one line: a tab character, or spaces up to the next tab stop.
    func insertTab() {
        guard case .space(let length) = indentController.indentStrategy, length > 0 else {
            insertText("\t")
            return
        }
        let insertions = selectedRanges.map { range -> (range: NSRange, text: String) in
            let column = visualColumn(at: range.location, tabLength: length)
            return (range, String(repeating: " ", count: length - column % length))
        }
        if insertions.count == 1 {
            insertText(insertions[0].text)
        } else {
            replaceRangesAtAllSelections(insertions)
        }
    }

    /// The column of `location` in its line, with tabs reaching to the next stop.
    private func visualColumn(at location: Int, tabLength: Int) -> Int {
        let row = lineManager.linePosition(at: location)?.row ?? 0
        // Far into a very long line the exact column is not worth reading it all.
        let start = max(lineManager.location(ofRow: row), location - 4_096)
        let text = stringView.substring(in: NSRange(location: start, length: location - start)) ?? ""
        return text.reduce(0) { $1 == "\t" ? $0 + tabLength - $0 % tabLength : $0 + 1 }
    }

    private func shiftSelectedLines(_ edit: (Int) -> LineEdit?) {
        let rows = contiguousRowGroups(in: selectedRanges, includingCollapsedFolds: true).joined()
        let textRows = rows.filter { lineManager.lineInfo(atRow: $0).length > 0 }
        // Empty lines between others get no trailing whitespace; on its own an empty line can be indented.
        let edits = (textRows.isEmpty ? Array(rows) : textRows).compactMap(edit)
        applyLineEdits(edits, actionName: L10n.Undo.ActionName.typing)
    }

    // MARK: - Moving lines

    func moveSelectedLinesUp() {
        moveLines(contiguousRowGroups(in: selectedRanges, includingCollapsedFolds: true),
                  down: false, actionName: L10n.Undo.ActionName.moveLinesUp)
    }

    func moveSelectedLinesDown() {
        moveLines(contiguousRowGroups(in: selectedRanges, includingCollapsedFolds: true),
                  down: true, actionName: L10n.Undo.ActionName.moveLinesDown)
    }

    /// Moves each group of rows past the line next to it, or past all of a collapsed fold. The neighbour is
    /// what gets cut and inserted, so the moved lines keep their folds, breakpoints and other markers.
    /// Nothing moves when one of the groups is already at the edge of the document.
    func moveLines(_ groups: [ClosedRange<Int>], down: Bool, actionName: String) {
        let service = MoveLinesService(stringView: stringView, lineManager: lineManager)
        var moves: [MoveLinesService.Move] = []
        for group in groups {
            let neighbour: ClosedRange<Int>
            if down {
                let row = group.upperBound + 1
                guard row < lineManager.lineCount else {
                    return
                }
                neighbour = row ... lastRowOfCollapsedFold(at: row)
            } else {
                var row = group.lowerBound - 1
                guard row >= 0 else {
                    return
                }
                while row > 0, foldingModel.isLineHidden(lineManager.lineID(atRow: row)) { row -= 1 }
                neighbour = row ... group.lowerBound - 1
            }
            moves.append(service.move(rows: group, past: neighbour))
        }
        // A move swaps two pieces of text, so it does not shift what is outside them.
        var index = 0
        let selections = selectedRanges.sorted { $0.location < $1.location }.map { range -> NSRange in
            let row = lineManager.row(containingCharacterAt: range.location) ?? max(lineManager.lineCount - 1, 0)
            while index < groups.count - 1, groups[index].upperBound < row { index += 1 }
            guard moves.indices.contains(index) else {
                return range
            }
            let location = range.location + moves[index].offset
            return NSRange(location: location, length: min(range.length, stringView.length - location))
        }
        applyLineEdits(moves.flatMap(\.edits), actionName: actionName, selections: selections)
    }
}
