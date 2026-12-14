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
    /// How many columns a tab advances to, for block selections and `j`/`k`.
    var tabWidth: Int { get }
    /// Re-indents the rows with the language's rules (`=`).
    func reindent(rows: ClosedRange<Int>)

    /// The rows on screen, for H, M, L and scrolling by pages.
    var visibleRows: ClosedRange<Int> { get }
    /// Scrolls so `row` sits at the top, centre or bottom of the screen (zt, zz, zb).
    func scroll(row: Int, to position: IDEVimScrollPosition)
    /// Scrolls by whole lines without moving the caret (⌃E, ⌃Y).
    func scroll(lines: Int)

    /// The first match of `pattern` (ICU syntax) that starts after `offset` going forward, or
    /// before it going backward. No wrapping: the engine wraps. With `startGroup` (a Vim `\zs`)
    /// the match starts where that group ends (`IDEVimRegex.matchRange`).
    func find(pattern: String, caseSensitive: Bool, startGroup: Int?, from offset: Int, forward: Bool) -> NSRange?

    /// The file the text is from, for marks that name a file (`mA`); nil for untitled text.
    var documentPath: String? { get }
    /// Names the document shown, untitled ones too, so marks stay with their document when the
    /// editor shows another tab; nil when the editor only ever shows one text.
    var documentKey: String? { get }
    /// Called after every change to the text, the engine's own and everyone else's (typing,
    /// undo, a formatter), so marks and the text typed in insert mode follow the edits. A batch
    /// edit calls it once per replacement, each in the text the earlier ones left.
    var onTextChange: ((IDEVimTextChange) -> Void)? { get set }
}

/// One replacement in the text. `range`, `start` and `oldEnd` describe the replaced text as it
/// was before the change; `replacement` took its place.
struct IDEVimTextChange {
    var range: NSRange
    var replacement: String
    var start: (row: Int, column: Int)
    var oldEnd: (row: Int, column: Int)

    var replacementLength: Int { (replacement as NSString).length }
    var delta: Int { replacementLength - range.length }

    /// Where the replacement ends, counting line breaks as the editor does.
    var newEnd: (row: Int, column: Int) {
        let units = Array(replacement.utf16)
        var breaks = 0
        var lastLineStart = 0
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == 0x0D {
                if index + 1 < units.count, units[index + 1] == 0x0A { index += 1 }
                breaks += 1
                lastLineStart = index + 1
            } else if unit == 0x0A || unit == 0x85 || unit == 0x2028 || unit == 0x2029 {
                breaks += 1
                lastLineStart = index + 1
            }
            index += 1
        }
        if breaks == 0 { return (start.row, start.column + units.count) }
        return (start.row + breaks, units.count - lastLineStart)
    }

    /// Where a mark at `position` (row and column before the change) is after it. As in Vim,
    /// a mark follows its line: rows below the change move by the lines it added or removed, a
    /// mark after the change on its last row follows the replacement's end, and a mark inside
    /// the replaced text keeps its row while the replacement still reaches it.
    func moved(_ position: (row: Int, column: Int)) -> (row: Int, column: Int) {
        let end = newEnd
        if position.row > oldEnd.row {
            return (position.row + end.row - oldEnd.row, position.column)
        }
        if position.row == oldEnd.row, position.column >= oldEnd.column {
            return (end.row, end.column + position.column - oldEnd.column)
        }
        if position.row < start.row || (position.row == start.row && position.column < start.column) {
            return position
        }
        return (min(position.row, end.row), position.column)
    }

    /// Where `offset` (in the text before the change) is after it: text after the change moves
    /// by its delta, and an offset inside the replaced text goes to its start.
    func moved(_ offset: Int) -> Int {
        if offset >= NSMaxRange(range) {
            return offset + delta
        }
        return min(offset, range.location)
    }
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

    // MARK: Screen columns

    // Block selections and `j`/`k` count columns as the screen shows them: a tab runs to the
    // next tab stop and a surrogate pair is one column. Wide characters still count as one.

    /// How many screen columns the character at `offset` takes when it starts at `column`.
    func displayWidth(at offset: Int, startingAt column: Int) -> Int {
        guard let unit = unit(at: offset) else { return 1 }
        if unit == 0x09 {
            let width = max(1, tabWidth)
            return width - column % width
        }
        return 1
    }

    /// The screen column the character at `offset` starts at.
    func displayColumn(of offset: Int) -> Int {
        let start = lineStart(row(at: offset))
        let end = min(offset, lineContentEnd(row(at: offset)))
        var column = 0
        var index = start
        while index < end {
            column += displayWidth(at: index, startingAt: column)
            index = nextCharacter(after: index)
        }
        // An offset past the content (the line break) sits one column per unit further on.
        return column + max(0, offset - max(end, index))
    }

    /// The screen column after the last character of the character at `offset`, less one: the
    /// last column it covers.
    func lastDisplayColumn(of offset: Int) -> Int {
        let column = displayColumn(of: offset)
        return column + displayWidth(at: offset, startingAt: column) - 1
    }

    /// How many screen columns the row's content takes.
    func displayWidth(ofRow row: Int) -> Int {
        let end = lineContentEnd(row)
        var column = 0
        var index = lineStart(row)
        while index < end {
            column += displayWidth(at: index, startingAt: column)
            index = nextCharacter(after: index)
        }
        return column
    }

    /// The character that covers screen `column` in the row, or the row's content end when the
    /// row is shorter.
    func offset(row: Int, displayColumn column: Int) -> Int {
        let end = lineContentEnd(row)
        var current = 0
        var index = lineStart(row)
        while index < end {
            let width = displayWidth(at: index, startingAt: current)
            if column < current + width { return index }
            current += width
            index = nextCharacter(after: index)
        }
        return end
    }

    /// The first character that starts at or after screen `column`, with how far short of it the
    /// row ends (the spaces that would pad the row out to `column`).
    func boundary(row: Int, displayColumn column: Int) -> (offset: Int, shortfall: Int) {
        let end = lineContentEnd(row)
        var current = 0
        var index = lineStart(row)
        while index < end, current < column {
            current += displayWidth(at: index, startingAt: current)
            index = nextCharacter(after: index)
        }
        return (index, max(0, column - current))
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
