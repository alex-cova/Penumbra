import AppKit
import Foundation

/// ⌃K, ⌃Y and ⌃T from the standard Cocoa key bindings, at every caret.
extension TextInputView {
    /// What ⌃K removed, one entry per caret, shared by every editor like NSTextView's kill buffer.
    static var killBuffer: [String] = []
    /// Where the carets were left by the last ⌃K, so a ⌃K straight after it adds to the buffer
    /// instead of replacing it, as in Emacs and NSTextView.
    private static var lastKill: (view: ObjectIdentifier, carets: [NSRange], length: Int)?

    /// Deletes from each caret to the end of its line, or the line break when the caret is
    /// already there, and keeps the text for ⌃Y. A selection is deleted as it is.
    func killToEndOfParagraph() {
        let carets = selectedRanges
        guard !carets.isEmpty else {
            return
        }
        let ranges = MultiSelectionController.normalize(carets.map(killRange(from:)))
        guard ranges.contains(where: { $0.length > 0 }) else {
            return
        }
        let killed = ranges.filter { $0.length > 0 }.map { stringView.substring(in: $0) ?? "" }
        if let lastKill = Self.lastKill, lastKill.view == ObjectIdentifier(self),
           lastKill.carets == carets, lastKill.length == stringView.length,
           Self.killBuffer.count == killed.count {
            Self.killBuffer = zip(Self.killBuffer, killed).map { $0 + $1 }
        } else {
            Self.killBuffer = killed
        }
        if isMultiCursorActive {
            replaceRangesAtAllSelections(ranges.map { ($0, "") })
        } else {
            replace(IndexedRange(ranges[0]), withText: "")
        }
        Self.lastKill = (ObjectIdentifier(self), selectedRanges, stringView.length)
    }

    /// Inserts the text of the last ⌃K: one entry per caret when the counts match, otherwise all
    /// of it at every caret.
    func yankKilledText() {
        guard !Self.killBuffer.isEmpty else {
            return
        }
        let carets = selectedRanges.sorted { $0.location < $1.location }
        if carets.count > 1, carets.count == Self.killBuffer.count {
            replaceRangesAtAllSelections(zip(carets, Self.killBuffer.map(prepareTextForInsertion)).map { ($0, $1) })
            return
        }
        let text = prepareTextForInsertion(Self.killBuffer.joined(separator: lineEndings.symbol))
        if isMultiCursorActive {
            insertTextAtAllSelections(text)
        } else if let selection {
            replace(IndexedRange(selection), withText: text)
        }
    }

    /// Swaps the characters on either side of each caret and moves past them; at the end of a
    /// line it swaps the last two. Selections and carets with nothing to swap stay as they are.
    func transposeCharacters() {
        let current = multiSelectionController.current
        let swaps = current.ranges.map(transposition(at:))
        let ranges = zip(current.ranges, swaps).map { selection, swap in swap?.range ?? selection }
        guard MultiSelectionController.normalize(ranges).count == ranges.count,
              replaceRangesAtAllSelections(swaps.compactMap { $0 }) else {
            return
        }
        // A swap keeps the text's length, so the selections that did not swap are still where they were.
        let selections = zip(current.ranges, swaps).map { selection, swap in
            swap.map { NSRange(location: $0.range.upperBound, length: 0) } ?? selection
        }
        applySelectedRanges(selections, reversed: current.reversed, primaryIndex: current.primaryIndex, notifyDelegate: false)
    }

    private func killRange(from caret: NSRange) -> NSRange {
        guard caret.length == 0 else {
            return caret
        }
        let location = min(max(caret.location, 0), stringView.length)
        let row = lineManager.row(containingCharacterAt: location) ?? max(lineManager.lineCount - 1, 0)
        let line = lineManager.lineInfo(atRow: row)
        let contentEnd = line.location + line.length
        let end = location < contentEnd ? contentEnd : min(line.location + line.totalLength, stringView.length)
        return NSRange(location: location, length: max(end - location, 0))
    }

    private func transposition(at caret: NSRange) -> (range: NSRange, text: String)? {
        guard caret.length == 0 else {
            return nil
        }
        let row = lineManager.row(containingCharacterAt: caret.location) ?? max(lineManager.lineCount - 1, 0)
        let line = lineManager.lineInfo(atRow: row)
        let contentEnd = line.location + line.length
        guard caret.location > line.location, caret.location <= contentEnd else {
            return nil
        }
        let boundary = caret.location < contentEnd
            ? caret.location
            : stringView.rangeOfComposedCharacterSequence(at: caret.location - 1).location
        guard boundary > line.location else {
            return nil
        }
        let first = stringView.rangeOfComposedCharacterSequence(at: boundary - 1)
        let second = stringView.rangeOfComposedCharacterSequence(at: boundary)
        guard first.location >= line.location, second.upperBound <= contentEnd,
              let firstText = stringView.substring(in: first),
              let secondText = stringView.substring(in: second) else {
            return nil
        }
        return (NSRange(location: first.location, length: second.upperBound - first.location), secondText + firstText)
    }
}
