import Foundation

@testable import Umbra

/// An in-memory buffer: the tests' editor, with an undo history of whole-text snapshots.
@MainActor
final class IDEVimStringBuffer: IDEVimBuffer {
    private(set) var storage: NSMutableString
    private var lineStarts: [Int] = [0]
    var selections: [NSRange]
    var isEditable = true
    var indentUnit = "    "
    var tabWidth = 4
    var documentPath: String?
    var documentKey: String?
    var onTextChange: ((IDEVimTextChange) -> Void)?
    /// Rows the fake screen shows; nil shows them all.
    var screenRows: ClosedRange<Int>?
    private(set) var scrollRequests: [(row: Int, position: IDEVimScrollPosition)] = []
    private var undoStack: [(String, [NSRange])] = []
    private var redoStack: [(String, [NSRange])] = []
    private var groupDepth = 0
    private var groupSnapshot: (String, [NSRange])?
    private var groupChanged = false
    /// Typing joins the open typing step until another kind of edit or an undo step closes it.
    private var typingOpen = false

    init(_ text: String, cursor: Int = 0) {
        storage = NSMutableString(string: text)
        selections = [NSRange(location: cursor, length: 0)]
        rebuildLines()
    }

    var string: String { storage as String }

    /// Every edit goes through here, so `onTextChange` hears it as the text view reports it.
    private func apply(_ range: NSRange, _ text: String) {
        let startRow = row(at: range.location)
        let endRow = row(at: NSMaxRange(range))
        let change = IDEVimTextChange(
            range: range,
            replacement: text,
            start: (startRow, range.location - lineStart(startRow)),
            oldEnd: (endRow, NSMaxRange(range) - lineStart(endRow))
        )
        storage.replaceCharacters(in: range, with: text)
        rebuildLines()
        onTextChange?(change)
    }

    /// Undo and redo swap the whole text: reported as the one stretch that differs.
    private func restore(_ text: String) {
        let old = NSString(string: storage)
        let new = text as NSString
        var prefix = 0
        while prefix < old.length, prefix < new.length, old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        var suffix = 0
        while suffix < old.length - prefix, suffix < new.length - prefix,
              old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) {
            suffix += 1
        }
        let range = NSRange(location: prefix, length: old.length - prefix - suffix)
        apply(range, new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix)))
    }

    private func rebuildLines() {
        lineStarts = [0]
        let count = storage.length
        var index = 0
        while index < count {
            let unit = storage.character(at: index)
            if unit == 0x0D, index + 1 < count, storage.character(at: index + 1) == 0x0A {
                index += 2
                lineStarts.append(index)
            } else if unit == 0x0A || unit == 0x0D {
                index += 1
                lineStarts.append(index)
            } else {
                index += 1
            }
        }
    }

    var length: Int { storage.length }
    var lineCount: Int { lineStarts.count }

    func row(at offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func lineStart(_ row: Int) -> Int {
        lineStarts[min(max(0, row), lineStarts.count - 1)]
    }

    func lineEnd(_ row: Int) -> Int {
        let clamped = min(max(0, row), lineStarts.count - 1)
        return clamped + 1 < lineStarts.count ? lineStarts[clamped + 1] : storage.length
    }

    func lineContentEnd(_ row: Int) -> Int {
        var end = lineEnd(row)
        let start = lineStart(row)
        if end > start, storage.character(at: end - 1) == 0x0A { end -= 1 }
        if end > start, storage.character(at: end - 1) == 0x0D { end -= 1 }
        return end
    }

    func unit(at offset: Int) -> UInt16? {
        guard offset >= 0, offset < storage.length else { return nil }
        return storage.character(at: offset)
    }

    func text(in range: NSRange) -> String {
        let start = min(max(0, range.location), storage.length)
        let end = min(max(start, NSMaxRange(range)), storage.length)
        return storage.substring(with: NSRange(location: start, length: end - start))
    }

    private func recordUndo() {
        if groupDepth > 0 {
            groupChanged = true
            return
        }
        undoStack.append((string, selections))
        redoStack.removeAll()
    }

    private func recordTypingUndo() {
        if typingOpen {
            if groupDepth > 0 { groupChanged = true }
            return
        }
        recordUndo()
        typingOpen = groupDepth == 0
    }

    private var holdingStep = false

    func beginUndoStep() {
        guard !holdingStep else { return }
        holdingStep = true
        if groupDepth == 0 {
            typingOpen = false
            groupSnapshot = (string, selections)
            groupChanged = false
        }
        groupDepth += 1
    }

    func endUndoStep() {
        guard holdingStep else { return }
        holdingStep = false
        closeGroupLevel()
    }

    private func closeGroupLevel() {
        groupDepth -= 1
        if groupDepth == 0, groupChanged, let snapshot = groupSnapshot {
            undoStack.append(snapshot)
            redoStack.removeAll()
        }
        if groupDepth == 0 { groupSnapshot = nil }
    }

    func replace(_ range: NSRange, with text: String) {
        guard isEditable else { return }
        typingOpen = false
        recordUndo()
        apply(range, text)
        selections = [NSRange(location: range.location + (text as NSString).length, length: 0)]
    }

    func replace(_ edits: [(range: NSRange, text: String)]) {
        guard isEditable, !edits.isEmpty else { return }
        typingOpen = false
        recordUndo()
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            apply(edit.range, edit.text)
        }
        let first = edits.min(by: { $0.range.location < $1.range.location })!
        selections = [NSRange(location: first.range.location, length: 0)]
    }

    func insertTyped(_ text: String) {
        guard isEditable else { return }
        // Several carets (a visual block insert) each get the text, last first.
        let carets = selections.sorted { $0.location > $1.location }
        recordTypingUndo()
        var typed = text
        if text == "\n" || text == "\r" {
            let row = row(at: selections.first?.location ?? 0)
            typed = "\n" + indentation(row)
        }
        let insertedLength = (typed as NSString).length
        var newCarets: [NSRange] = []
        for caret in carets {
            apply(caret, typed)
            newCarets = newCarets.map { NSRange(location: $0.location + insertedLength - caret.length, length: 0) }
            newCarets.append(NSRange(location: caret.location + insertedLength, length: 0))
        }
        selections = newCarets.sorted { $0.location < $1.location }
    }

    func deleteBackward() {
        guard isEditable, let caret = selections.first else { return }
        var range = caret
        if caret.length == 0 {
            guard caret.location > 0 else { return }
            let start = previousCharacter(before: caret.location)
            range = NSRange(location: start, length: caret.location - start)
        }
        recordTypingUndo()
        apply(range, "")
        selections = [NSRange(location: range.location, length: 0)]
    }

    func performEditGroup(_ body: () -> Void) {
        if groupDepth == 0 {
            typingOpen = false
            groupSnapshot = (string, selections)
            groupChanged = false
        }
        groupDepth += 1
        body()
        closeGroupLevel()
    }

    func undo() {
        endUndoStep()
        typingOpen = false
        guard let (text, carets) = undoStack.popLast() else { return }
        redoStack.append((string, selections))
        restore(text)
        selections = carets
    }

    func redo() {
        endUndoStep()
        typingOpen = false
        guard let (text, carets) = redoStack.popLast() else { return }
        undoStack.append((string, selections))
        restore(text)
        selections = carets
    }

    func reindent(rows: ClosedRange<Int>) {}

    var visibleRows: ClosedRange<Int> {
        screenRows ?? 0...lastRow
    }

    func scroll(row: Int, to position: IDEVimScrollPosition) {
        scrollRequests.append((row, position))
    }

    func scroll(lines: Int) {}

    func find(pattern: String, caseSensitive: Bool, startGroup: Int?, from offset: Int, forward: Bool) -> NSRange? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: caseSensitive ? [.anchorsMatchLines] : [.anchorsMatchLines, .caseInsensitive]
        ) else { return nil }
        let full = NSRange(location: 0, length: storage.length)
        let matches = regex.matches(in: string, range: full).map { IDEVimRegex.matchRange($0, startGroup: startGroup) }
        if forward {
            return matches.first { $0.location > offset }
        }
        return matches.last { $0.location < offset }
    }
}
