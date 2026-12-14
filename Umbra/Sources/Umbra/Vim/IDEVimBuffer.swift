import Foundation

/// What Vim mode needs from an editor. Offsets and lengths are UTF-16 units, rows are zero-based,
/// and a row's "content" is the line without its line break. `IDEVimTextViewBuffer` serves a
/// `TextView`; `IDEVimStringBuffer` serves the tests.
@MainActor
protocol IDEVimBuffer: AnyObject {
    var length: Int { get }
    var lineCount: Int { get }
    /// The row the offset is on (an offset on a line break belongs to that line).
    func row(at offset: Int) -> Int
    func lineStart(_ row: Int) -> Int
    /// Where the row's content ends, before its line break.
    func lineContentEnd(_ row: Int) -> Int
    /// Where the next row starts (after the line break), or the document's length on the last row.
    func lineEnd(_ row: Int) -> Int
    /// One UTF-16 unit, or nil outside the text.
    func unit(at offset: Int) -> UInt16?
    func text(in range: NSRange) -> String

    /// The selections, the first being the primary one. A caret is a zero-length range.
    var selections: [NSRange] { get set }
    var isEditable: Bool { get }

    func replace(_ range: NSRange, with text: String)
    /// Several non-overlapping replacements as one edit (visual block).
    func replace(_ edits: [(range: NSRange, text: String)])
    /// Types text at the selections as the user would (auto-indent after a line break).
    func insertTyped(_ text: String)
    /// Deletes one character backwards as Backspace would.
    func deleteBackward()
    /// Runs `body` as one undo step.
    func performEditGroup(_ body: () -> Void)
    /// Opens an undo step that stays open across keys until `endUndoStep()`, so an insert or a
    /// change undoes as one step. Undo and redo close it first.
    func beginUndoStep()
    func endUndoStep()
    func undo()
    func redo()

    /// One indent level as the editor inserts it (a tab or spaces).
    var indentUnit: String { get }
    /// Re-indents the rows with the language's rules (`=`).
    func reindent(rows: ClosedRange<Int>)

    /// The rows on screen, for H, M, L and scrolling by pages.
    var visibleRows: ClosedRange<Int> { get }
    /// Scrolls so `row` sits at the top, centre or bottom of the screen (zt, zz, zb).
    func scroll(row: Int, to position: IDEVimScrollPosition)
    /// Scrolls by whole lines without moving the caret (⌃E, ⌃Y).
    func scroll(lines: Int)

    /// The first match of `pattern` (ICU syntax) that starts after `offset` going forward, or
    /// before it going backward. No wrapping: the engine wraps.
    func find(pattern: String, caseSensitive: Bool, from offset: Int, forward: Bool) -> NSRange?
}

enum IDEVimScrollPosition: Equatable {
    case top, center, bottom
}

extension IDEVimBuffer {
    var lastRow: Int { max(0, lineCount - 1) }

    func lineContentRange(_ row: Int) -> NSRange {
        let start = lineStart(row)
        return NSRange(location: start, length: lineContentEnd(row) - start)
    }

    func lineText(_ row: Int) -> String {
        text(in: lineContentRange(row))
    }

    func isEmptyRow(_ row: Int) -> Bool {
        lineStart(row) == lineContentEnd(row)
    }

    func column(of offset: Int) -> Int {
        offset - lineStart(row(at: offset))
    }

    /// The first non-blank character of the row, or its content end when it has none.
    func firstNonBlank(_ row: Int) -> Int {
        var offset = lineStart(row)
        let end = lineContentEnd(row)
        while offset < end, let unit = unit(at: offset), IDEVimCharacters.isBlank(unit) {
            offset += 1
        }
        return offset
    }

    /// The leading blanks of the row.
    func indentation(_ row: Int) -> String {
        let start = lineStart(row)
        return text(in: NSRange(location: start, length: firstNonBlank(row) - start))
    }

    /// The last offset a normal-mode cursor may sit on in the row: its last character, or the
    /// row's start when it is empty.
    func lastCursorOffset(_ row: Int) -> Int {
        let start = lineStart(row)
        let end = lineContentEnd(row)
        guard end > start else { return start }
        var last = end - 1
        // Step back off the low half of a surrogate pair.
        if last > start, let unit = unit(at: last), UTF16.isTrailSurrogate(unit) {
            last -= 1
        }
        return last
    }

    /// `offset` moved onto a character a normal-mode cursor may sit on (never past the content).
    func clampedCursor(_ offset: Int) -> Int {
        let bounded = min(max(0, offset), length)
        let row = row(at: bounded)
        return min(max(bounded, lineStart(row)), lastCursorOffset(row))
    }

    /// The offset of the character after the one at `offset` (a surrogate pair counts as one).
    func nextCharacter(after offset: Int) -> Int {
        guard let unit = unit(at: offset) else { return offset + 1 }
        return UTF16.isLeadSurrogate(unit) ? offset + 2 : offset + 1
    }

    /// The offset of the character before `offset`.
    func previousCharacter(before offset: Int) -> Int {
        guard offset > 0 else { return 0 }
        if offset >= 2, let unit = unit(at: offset - 1), UTF16.isTrailSurrogate(unit) {
            return offset - 2
        }
        return offset - 1
    }

    /// The offset of `column` in the row, or the closest one it has.
    func offset(row: Int, column: Int) -> Int {
        let start = lineStart(row)
        let end = lineContentEnd(row)
        // `column` may be Int.max after `$`, so clamp before adding.
        return start + min(max(0, column), end - start)
    }

    var cursor: Int {
        selections.first?.location ?? 0
    }
}

/// Character classes for word motions and text objects.
enum IDEVimCharacters {
    static func isBlank(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09
    }

    static func isLineBreak(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D
    }

    static func isWord(_ unit: UInt16) -> Bool {
        if unit == 0x5F { return true }
        if unit < 0x80 {
            return (unit >= 0x30 && unit <= 0x39) || (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A)
        }
        // Letters outside ASCII (and the halves of a surrogate pair) count as word characters,
        // as in Vim with its default 'iskeyword'.
        if UTF16.isLeadSurrogate(unit) || UTF16.isTrailSurrogate(unit) { return true }
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    /// 0 for blanks and line breaks, 1 for punctuation, 2 for word characters. With `bigWord`
    /// every non-blank is class 2 (W, B, E, iW).
    static func kind(_ unit: UInt16, bigWord: Bool) -> Int {
        if isBlank(unit) || isLineBreak(unit) { return 0 }
        if bigWord { return 2 }
        return isWord(unit) ? 2 : 1
    }
}
