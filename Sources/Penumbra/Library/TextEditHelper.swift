import Foundation

struct TextEditResult {
    let textChange: TextChange
    let lineChangeSet: LineChangeSet
    var didAddOrRemoveLines: Bool {
        if lineChangeSet.structureRebuilt {
            return true
        }
        let didAddLines = !lineChangeSet.insertedLines.isEmpty
        let didRemoveLines = !lineChangeSet.removedLines.isEmpty
        return didAddLines || didRemoveLines
    }
}

final class TextEditHelper {
    /// An edit that inserts or removes more lines than this rebuilds the line index in one pass.
    /// Inserting line by line is tens of microseconds per line, so a few hundred thousand lines
    /// blocks the main thread for seconds. The threshold stays above anything a keystroke does.
    static let bulkLineEditThreshold = 2_048

    private let stringView: StringView
    private let lineManager: LineManager
    private let lineEndings: LineEnding

    init(stringView: StringView, lineManager: LineManager, lineEndings: LineEnding) {
        self.stringView = stringView
        self.lineManager = lineManager
        self.lineEndings = lineEndings
    }

    func replaceText(in range: NSRange, with newString: String) -> TextEditResult {
        let snapped = snappingToScalarBoundaries(range)
        let documentLength = stringView.length
        let location = min(max(snapped.location, 0), documentLength)
        let clampedLength = min(max(snapped.length, 0), documentLength - location)
        let range = NSRange(location: location, length: clampedLength)
        let nsNewString = newString as NSString
        let byteRange = ByteRange(utf16Range: range)
        let oldEndLinePosition = lineManager.linePosition(at: range.location + range.length)
            ?? lineManager.linePosition(at: documentLength)
            ?? LinePosition(row: 0, column: 0)
        let hadUnicodeLineBreaks = lineManager.hasUnicodeLineBreaks
        let lspOldEndLinePosition = hadUnicodeLineBreaks
            ? lineManager.lspLinePosition(at: range.location + range.length) ?? oldEndLinePosition
            : oldEndLinePosition
        if spansBulkLines(removed: range, inserted: newString) {
            return replaceByRebuildingLineIndex(
                range: range,
                newString: newString,
                nsNewString: nsNewString,
                byteRange: byteRange,
                oldEndLinePosition: oldEndLinePosition,
                lspOldEndLinePosition: lspOldEndLinePosition,
                hadUnicodeLineBreaks: hadUnicodeLineBreaks
            )
        }
        stringView.replaceText(in: range, with: newString)
        let lineChangeSet = LineChangeSet()
        let lineChangeSetFromRemovingCharacters = lineManager.removeCharacters(in: range)
        lineChangeSet.union(with: lineChangeSetFromRemovingCharacters)
        let lineChangeSetFromInsertingCharacters = lineManager.insert(nsNewString, at: range.location)
        lineChangeSet.union(with: lineChangeSetFromInsertingCharacters)
        let startLinePosition = lineManager.linePosition(at: range.location)
            ?? LinePosition(row: 0, column: 0)
        let newEndLinePosition = lineManager.linePosition(at: range.location + nsNewString.length)
            ?? startLinePosition
        let lspStartLinePosition = hadUnicodeLineBreaks
            ? lineManager.lspLinePosition(at: range.location) ?? startLinePosition
            : startLinePosition
        let textChange = TextChange(byteRange: byteRange,
                                    bytesAdded: newString.byteCount,
                                    oldEndLinePosition: oldEndLinePosition,
                                    startLinePosition: startLinePosition,
                                    newEndLinePosition: newEndLinePosition,
                                    lspStartLinePosition: lspStartLinePosition,
                                    lspOldEndLinePosition: lspOldEndLinePosition)
        return TextEditResult(textChange: textChange, lineChangeSet: lineChangeSet)
    }

    func string(byApplying batchReplaceSet: BatchReplaceSet) -> NSString {
        _ = apply(batchReplaceSet)
        return (stringView.substring(in: NSRange(location: 0, length: stringView.length)) ?? "") as NSString
    }

    /// Result of applying a batch replacement, including its inverse — replacing
    /// `inverseReplacements` in the resulting document restores the original.
    /// `inverseReplacements` is sized to the edited ranges (like a normal single-edit undo
    /// delta), not to the whole document, so it can back an undo registration without cloning
    /// the full string. See PERFORMANCE_AUDIT.md Phase 2 #7.
    struct BatchApplication {
        let inverseReplacements: [BatchReplaceSet.Replacement]
        /// Each applied replacement in the order it landed. Ranges are in the coordinates of
        /// the text as it was at that moment (already shifted by earlier replacements in the
        /// batch), so consumers can replay them sequentially — the same contract single
        /// keystrokes give `didChangeContent` one at a time.
        let appliedEdits: [AppliedEdit]
        /// Lines whose text, length or existence the batch changed. A line outside this set still
        /// holds the text it had before, whatever row it moved to. IDs only: holding the nodes
        /// would make every later insert and removal in the batch walk them.
        let touchedLineIDs: Set<DocumentLineNodeID>
        /// At least one replacement rebuilt the line index. `touchedLineIDs` does not name the
        /// lines that existed before that rebuild.
        var structureRebuilt: Bool = false
    }

    /// One applied batch replacement with the line positions a `TextContentChange` needs.
    struct AppliedEdit {
        let range: NSRange
        let text: String
        let start: LinePosition
        let oldEnd: LinePosition
        let lspStart: LinePosition
        let lspOldEnd: LinePosition
    }

    func apply(_ batchReplaceSet: BatchReplaceSet) -> BatchApplication {
        let sortedReplacements = batchReplaceSet.replacements.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var totalChangeInLength = 0
        var replacedRanges: [NSRange] = []
        var inverseReplacements: [BatchReplaceSet.Replacement] = []
        var appliedEdits: [AppliedEdit] = []
        var touchedLineIDs: Set<DocumentLineNodeID> = []
        var structureRebuilt = false
        for replacement in sortedReplacements where !replacedRanges.contains(where: { $0.overlaps(replacement.range) }) {
            let range = replacement.range
            let adjustedRange = snappingToScalarBoundaries(
                NSRange(location: range.location + totalChangeInLength, length: range.length)
            )
            let oldText = stringView.substring(in: adjustedRange) ?? ""
            let oldEnd = lineManager.linePosition(at: adjustedRange.location + adjustedRange.length)
                ?? lineManager.linePosition(at: stringView.length)
                ?? LinePosition(row: 0, column: 0)
            let result = replaceText(in: adjustedRange, with: replacement.text)
            let lineChangeSet = result.lineChangeSet
            if lineChangeSet.structureRebuilt {
                structureRebuilt = true
                touchedLineIDs = []
            }
            touchedLineIDs.formUnion(lineChangeSet.editedLines.map(\.id))
            touchedLineIDs.formUnion(lineChangeSet.insertedLines.map(\.id))
            touchedLineIDs.formUnion(lineChangeSet.removedLines.map(\.id))
            let start = lineManager.linePosition(at: adjustedRange.location)
                ?? LinePosition(row: 0, column: 0)
            appliedEdits.append(AppliedEdit(range: adjustedRange, text: replacement.text, start: start, oldEnd: oldEnd,
                                            lspStart: result.textChange.lspStartLinePosition,
                                            lspOldEnd: result.textChange.lspOldEndLinePosition))
            replacedRanges.append(replacement.range)
            totalChangeInLength += replacement.text.utf16.count - adjustedRange.length
            let newRange = NSRange(location: adjustedRange.location, length: (replacement.text as NSString).length)
            inverseReplacements.append(BatchReplaceSet.Replacement(range: newRange, text: oldText))
        }
        return BatchApplication(inverseReplacements: inverseReplacements,
                                appliedEdits: appliedEdits,
                                touchedLineIDs: touchedLineIDs,
                                structureRebuilt: structureRebuilt)
    }

    /// True when the removed line span or the inserted newline count is past
    /// ``bulkLineEditThreshold``. The insertion scan stops at the threshold.
    private func spansBulkLines(removed range: NSRange, inserted newString: String) -> Bool {
        let startRow = lineManager.linePosition(at: range.location)?.row ?? 0
        let endOffset = range.location + range.length
        let endRow = lineManager.linePosition(at: endOffset)?.row
            ?? lineManager.linePosition(at: stringView.length)?.row
            ?? startRow
        if endRow - startRow > Self.bulkLineEditThreshold {
            return true
        }
        var newlines = 0
        var previousWasCR = false
        for byte in newString.utf8 {
            let isBreak = byte == 0x0A || byte == 0x0D
            if isBreak && !(byte == 0x0A && previousWasCR) {
                newlines += 1
                if newlines > Self.bulkLineEditThreshold {
                    return true
                }
            }
            previousWasCR = byte == 0x0D
        }
        return false
    }

    private func replaceByRebuildingLineIndex(
        range: NSRange,
        newString: String,
        nsNewString: NSString,
        byteRange: ByteRange,
        oldEndLinePosition: LinePosition,
        lspOldEndLinePosition: LinePosition,
        hadUnicodeLineBreaks: Bool
    ) -> TextEditResult {
        let oldLineCount = lineManager.lineCount
        stringView.replaceText(in: range, with: newString)
        lineManager.rebuild(afterReplacing: range, with: nsNewString)
        let lineChangeSet = LineChangeSet()
        lineChangeSet.markStructureRebuilt(fromLineCount: oldLineCount, toLineCount: lineManager.lineCount)
        let startLinePosition = lineManager.linePosition(at: range.location) ?? LinePosition(row: 0, column: 0)
        let newEndLinePosition = lineManager.linePosition(at: range.location + nsNewString.length) ?? startLinePosition
        let lspStartLinePosition = hadUnicodeLineBreaks
            ? lineManager.lspLinePosition(at: range.location) ?? startLinePosition
            : startLinePosition
        let textChange = TextChange(
            byteRange: byteRange,
            bytesAdded: newString.byteCount,
            oldEndLinePosition: oldEndLinePosition,
            startLinePosition: startLinePosition,
            newEndLinePosition: newEndLinePosition,
            lspStartLinePosition: lspStartLinePosition,
            lspOldEndLinePosition: lspOldEndLinePosition
        )
        return TextEditResult(textChange: textChange, lineChangeSet: lineChangeSet)
    }

    private func snappingToScalarBoundaries(_ range: NSRange) -> NSRange {
        GraphemeBoundary.snapToScalars(range, utf16Length: stringView.length) {
            stringView.substring(in: $0)
        }
    }
}
