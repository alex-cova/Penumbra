import Foundation

/// A cursor motion. Each says where the cursor goes and, for an operator, how the text between
/// is taken: by whole lines, or by characters with the target included or left out.
enum IDEVimMotion: Equatable {
    case left, right, up, down
    case wordForward(big: Bool)
    case wordBackward(big: Bool)
    case wordEnd(big: Bool)
    case wordEndBackward(big: Bool)
    case lineStart                  // 0
    case firstNonBlank              // ^
    case lineEnd                    // $
    case lastNonBlank               // g_
    case column                     // |
    case firstNonBlankDown          // _ (count - 1 lines down)
    case nextLineFirstNonBlank      // + and Enter
    case previousLineFirstNonBlank  // -
    case documentStart              // gg
    case documentEnd                // G
    case findCharacter(Character, forward: Bool, till: Bool)
    case repeatFind(reversed: Bool) // ; and ,
    case matchingPair               // %
    case paragraphForward           // }
    case paragraphBackward          // {
    case screenTop, screenMiddle, screenBottom
    case searchNext(reversed: Bool) // n and N
    case searchWord(forward: Bool, whole: Bool) // * # g* g#
    case mark(Character, linewise: Bool)
    case screenDownHalf, screenUpHalf

    /// Whether the motion takes whole lines under an operator.
    var isLinewise: Bool {
        switch self {
        case .up, .down, .firstNonBlankDown, .nextLineFirstNonBlank, .previousLineFirstNonBlank,
             .documentStart, .documentEnd, .screenTop, .screenMiddle, .screenBottom,
             .screenDownHalf, .screenUpHalf:
            return true
        case .mark(_, let linewise):
            return linewise
        default:
            return false
        }
    }

    /// Whether the target character is part of what an operator takes (characterwise motions).
    var isInclusive: Bool {
        switch self {
        case .wordEnd, .wordEndBackward, .lineEnd, .lastNonBlank, .matchingPair:
            return true
        case .findCharacter(_, let forward, _):
            return forward
        default:
            return false
        }
    }

    /// Motions that set the context mark, so `` `` `` and `''` return.
    var isJump: Bool {
        switch self {
        case .documentStart, .documentEnd, .matchingPair, .paragraphForward, .paragraphBackward,
             .screenTop, .screenMiddle, .screenBottom, .searchNext, .searchWord, .mark:
            return true
        default:
            return false
        }
    }

    /// Up and down keep the column the cursor wanted.
    var keepsDesiredColumn: Bool {
        switch self {
        case .up, .down, .screenDownHalf, .screenUpHalf: return true
        default: return false
        }
    }
}

/// Where a motion lands.
struct IDEVimMotionTarget: Equatable {
    var offset: Int
    /// For `.findCharacter` repeated by `;`: whether it behaved inclusively.
    var inclusive: Bool
    var linewise: Bool
}

/// The state a motion reads besides the text: the last f/t, the last search and the marks.
@MainActor
protocol IDEVimMotionContext: AnyObject {
    var lastFind: (character: Character, forward: Bool, till: Bool)? { get set }
    var lastSearch: (pattern: String, forward: Bool)? { get set }
    /// The screen column `j` and `k` aim for, or nil for the cursor's own.
    var desiredColumn: Int? { get }
    /// Whether a search for `pattern` tells case apart (`:set ignorecase smartcase`).
    func searchIsCaseSensitive(_ pattern: String) -> Bool
    func markOffset(_ name: Character) -> Int?
    func noteSearchMessage(_ message: String)
}

@MainActor
enum IDEVimMotions {
    /// Resolves a motion from `cursor`. `count` is the typed count (nil when none was typed).
    static func resolve(
        _ motion: IDEVimMotion,
        from cursor: Int,
        count: Int?,
        in buffer: IDEVimBuffer,
        context: IDEVimMotionContext
    ) -> IDEVimMotionTarget? {
        let times = max(1, count ?? 1)
        var inclusive = motion.isInclusive
        let linewise = motion.isLinewise
        func done(_ offset: Int?) -> IDEVimMotionTarget? {
            offset.map { IDEVimMotionTarget(offset: $0, inclusive: inclusive, linewise: linewise) }
        }
        let row = buffer.row(at: cursor)
        switch motion {
        case .left:
            let start = buffer.lineStart(row)
            guard cursor > start else { return nil }
            var offset = cursor
            for _ in 0..<times where offset > start {
                offset = buffer.previousCharacter(before: offset)
            }
            return done(offset)
        case .right:
            // An operator may reach the line's end (`dl` on the last character); the engine
            // clamps a plain cursor move back onto the last character.
            let end = buffer.lineContentEnd(row)
            guard cursor < end else { return nil }
            var offset = cursor
            for _ in 0..<times where offset < end {
                offset = buffer.nextCharacter(after: offset)
            }
            return done(min(offset, end))
        case .up, .down:
            let targetRow = motion == .up ? row - times : row + times
            guard (motion == .up && row > 0) || (motion == .down && row < buffer.lastRow) else { return nil }
            let clampedRow = min(max(0, targetRow), buffer.lastRow)
            let column = context.desiredColumn ?? buffer.displayColumn(of: cursor)
            return done(buffer.offset(row: clampedRow, displayColumn: column))
        case .screenDownHalf, .screenUpHalf:
            let visible = buffer.visibleRows
            let half = max(1, count ?? (visible.count / 2))
            let down = motion == .screenDownHalf
            guard (down && row < buffer.lastRow) || (!down && row > 0) else { return nil }
            let targetRow = min(max(0, down ? row + half : row - half), buffer.lastRow)
            let column = context.desiredColumn ?? buffer.displayColumn(of: cursor)
            return done(buffer.offset(row: targetRow, displayColumn: column))
        case .wordForward(let big):
            var offset = cursor
            for _ in 0..<times {
                guard let next = wordForward(from: offset, big: big, in: buffer) else { break }
                offset = next
            }
            return offset == cursor ? nil : done(offset)
        case .wordBackward(let big):
            var offset = cursor
            for _ in 0..<times {
                guard let next = wordBackward(from: offset, big: big, in: buffer) else { break }
                offset = next
            }
            return offset == cursor ? nil : done(offset)
        case .wordEnd(let big):
            var offset = cursor
            for _ in 0..<times {
                guard let next = wordEnd(from: offset, big: big, in: buffer) else { break }
                offset = next
            }
            return offset == cursor ? nil : done(offset)
        case .wordEndBackward(let big):
            var offset = cursor
            for _ in 0..<times {
                guard let next = wordEndBackward(from: offset, big: big, in: buffer) else { break }
                offset = next
            }
            return offset == cursor ? nil : done(offset)
        case .lineStart:
            return done(buffer.lineStart(row))
        case .firstNonBlank:
            return done(buffer.firstNonBlank(row))
        case .lineEnd:
            let targetRow = min(row + times - 1, buffer.lastRow)
            return done(buffer.lastCursorOffset(targetRow))
        case .lastNonBlank:
            let targetRow = min(row + times - 1, buffer.lastRow)
            var offset = buffer.lineContentEnd(targetRow)
            let start = buffer.lineStart(targetRow)
            while offset > start, let unit = buffer.unit(at: offset - 1), IDEVimCharacters.isBlank(unit) {
                offset -= 1
            }
            return done(max(start, offset - 1))
        case .column:
            return done(buffer.offset(row: row, column: times - 1))
        case .firstNonBlankDown:
            return done(buffer.firstNonBlank(min(row + times - 1, buffer.lastRow)))
        case .nextLineFirstNonBlank:
            guard row < buffer.lastRow else { return nil }
            return done(buffer.firstNonBlank(min(row + times, buffer.lastRow)))
        case .previousLineFirstNonBlank:
            guard row > 0 else { return nil }
            return done(buffer.firstNonBlank(max(row - times, 0)))
        case .documentStart:
            let targetRow = min(max(0, (count ?? 1) - 1), buffer.lastRow)
            return done(buffer.firstNonBlank(targetRow))
        case .documentEnd:
            let targetRow = count.map { min(max(0, $0 - 1), buffer.lastRow) } ?? buffer.lastRow
            return done(buffer.firstNonBlank(targetRow))
        case .findCharacter(let character, let forward, let till):
            context.lastFind = (character, forward, till)
            return done(findCharacter(character, forward: forward, till: till, times: times, from: cursor, in: buffer, repeating: false))
        case .repeatFind(let reversed):
            guard let last = context.lastFind else { return nil }
            let forward = reversed ? !last.forward : last.forward
            inclusive = forward
            return done(findCharacter(last.character, forward: forward, till: last.till, times: times, from: cursor, in: buffer, repeating: true))
        case .matchingPair:
            if let count {
                // N% goes to N percent of the file.
                let targetRow = min(buffer.lastRow, max(0, (count * buffer.lineCount + 99) / 100 - 1))
                inclusive = false
                return IDEVimMotionTarget(offset: buffer.firstNonBlank(targetRow), inclusive: false, linewise: true)
            }
            return done(matchingPair(from: cursor, in: buffer))
        case .paragraphForward:
            var targetRow = row
            for _ in 0..<times {
                while targetRow < buffer.lastRow, buffer.isEmptyRow(targetRow) { targetRow += 1 }
                while targetRow < buffer.lastRow, !buffer.isEmptyRow(targetRow) { targetRow += 1 }
            }
            if targetRow == buffer.lastRow, !buffer.isEmptyRow(targetRow) {
                inclusive = true
                return done(buffer.lastCursorOffset(targetRow))
            }
            return done(buffer.lineStart(targetRow))
        case .paragraphBackward:
            var targetRow = row
            for _ in 0..<times {
                while targetRow > 0, buffer.isEmptyRow(targetRow) { targetRow -= 1 }
                while targetRow > 0, !buffer.isEmptyRow(targetRow) { targetRow -= 1 }
            }
            return done(buffer.lineStart(targetRow))
        case .screenTop, .screenMiddle, .screenBottom:
            let visible = buffer.visibleRows
            let targetRow: Int
            switch motion {
            case .screenTop: targetRow = min(visible.upperBound, visible.lowerBound + times - 1)
            case .screenBottom: targetRow = max(visible.lowerBound, visible.upperBound - times + 1)
            default: targetRow = (visible.lowerBound + visible.upperBound) / 2
            }
            return done(buffer.firstNonBlank(min(targetRow, buffer.lastRow)))
        case .searchNext(let reversed):
            guard let last = context.lastSearch else {
                context.noteSearchMessage("No previous search")
                return nil
            }
            let forward = reversed ? !last.forward : last.forward
            return done(search(last.pattern, forward: forward, times: times, from: cursor, in: buffer, context: context))
        case .searchWord(let forward, let whole):
            guard let word = wordUnderCursor(cursor, in: buffer) else {
                context.noteSearchMessage("No string under cursor")
                return nil
            }
            let wholeWord = whole && word.text.utf16.allSatisfy(IDEVimCharacters.isWord)
            let pattern = IDEVimRegex.vimWordPattern(word.text, whole: wholeWord)
            context.lastSearch = (pattern, forward)
            context.noteSearchMessage((forward ? "/" : "?") + pattern)
            // From the word's start, so `#` skips the word the cursor is in and `*` the rest of it.
            let start = forward ? NSMaxRange(word.range) - 1 : word.range.location
            return done(search(pattern, forward: forward, times: times, from: start, in: buffer, context: context, caseSensitive: true))
        case .mark(let name, _):
            guard let offset = context.markOffset(name) else { return nil }
            let bounded = min(offset, buffer.length)
            return done(linewise ? buffer.firstNonBlank(buffer.row(at: bounded)) : bounded)
        }
    }

    // MARK: - Words

    private static func kind(_ offset: Int, big: Bool, in buffer: IDEVimBuffer) -> Int {
        buffer.unit(at: offset).map { IDEVimCharacters.kind($0, bigWord: big) } ?? 0
    }

    private static func isLineBreak(_ offset: Int, in buffer: IDEVimBuffer) -> Bool {
        buffer.unit(at: offset).map(IDEVimCharacters.isLineBreak) ?? false
    }

    /// An empty line's start: a line whose content is empty, which word motions stop on.
    private static func isEmptyLine(at offset: Int, in buffer: IDEVimBuffer) -> Bool {
        let row = buffer.row(at: offset)
        return buffer.lineStart(row) == offset && buffer.isEmptyRow(row)
    }

    /// `w`: the start of the next word, an empty line, or the end of the text.
    static func wordForward(from cursor: Int, big: Bool, in buffer: IDEVimBuffer) -> Int? {
        let length = buffer.length
        guard cursor < length else { return nil }
        var offset = cursor
        let startKind = kind(offset, big: big, in: buffer)
        if startKind != 0 {
            while offset < length, kind(offset, big: big, in: buffer) == startKind {
                offset = buffer.nextCharacter(after: offset)
            }
        }
        while offset < length {
            guard let unit = buffer.unit(at: offset) else { break }
            if IDEVimCharacters.isLineBreak(unit) {
                offset = buffer.lineEnd(buffer.row(at: offset))
                if offset < length, isEmptyLine(at: offset, in: buffer) {
                    return offset
                }
                continue
            }
            if IDEVimCharacters.isBlank(unit) {
                offset += 1
                continue
            }
            break
        }
        return min(offset, length)
    }

    /// `b`: the start of this word if inside one, else of the previous word or empty line.
    static func wordBackward(from cursor: Int, big: Bool, in buffer: IDEVimBuffer) -> Int? {
        guard cursor > 0 else { return nil }
        var offset = buffer.previousCharacter(before: cursor)
        while offset > 0, kind(offset, big: big, in: buffer) == 0 {
            if isEmptyLine(at: offset, in: buffer) { return offset }
            offset = buffer.previousCharacter(before: offset)
        }
        if kind(offset, big: big, in: buffer) == 0 {
            return 0
        }
        let wordKind = kind(offset, big: big, in: buffer)
        while offset > 0 {
            let previous = buffer.previousCharacter(before: offset)
            guard kind(previous, big: big, in: buffer) == wordKind else { break }
            offset = previous
        }
        return offset
    }

    /// `e`: the last character of this word if not already there, else of the next one.
    static func wordEnd(from cursor: Int, big: Bool, in buffer: IDEVimBuffer) -> Int? {
        let length = buffer.length
        guard cursor + 1 < length else { return nil }
        var offset = buffer.nextCharacter(after: cursor)
        while offset < length, kind(offset, big: big, in: buffer) == 0 {
            offset = buffer.nextCharacter(after: offset)
        }
        guard offset < length else { return nil }
        let wordKind = kind(offset, big: big, in: buffer)
        while true {
            let next = buffer.nextCharacter(after: offset)
            guard next < length, kind(next, big: big, in: buffer) == wordKind else { break }
            offset = next
        }
        return offset
    }

    /// `ge`: the last character of the previous word.
    static func wordEndBackward(from cursor: Int, big: Bool, in buffer: IDEVimBuffer) -> Int? {
        guard cursor > 0 else { return nil }
        var offset = cursor
        let startKind = kind(offset, big: big, in: buffer)
        if startKind != 0 {
            while offset > 0, kind(buffer.previousCharacter(before: offset), big: big, in: buffer) == startKind {
                offset = buffer.previousCharacter(before: offset)
            }
        }
        guard offset > 0 else { return 0 }
        offset = buffer.previousCharacter(before: offset)
        while offset > 0, kind(offset, big: big, in: buffer) == 0 {
            if isEmptyLine(at: offset, in: buffer) { return offset }
            offset = buffer.previousCharacter(before: offset)
        }
        return offset
    }

    /// The keyword under or after the cursor on its line, else the run of punctuation there,
    /// for `*` and `#`.
    static func wordUnderCursor(_ cursor: Int, in buffer: IDEVimBuffer) -> (text: String, range: NSRange)? {
        let row = buffer.row(at: cursor)
        let lineStart = buffer.lineStart(row)
        let end = buffer.lineContentEnd(row)
        var offset = cursor
        while offset < end, let unit = buffer.unit(at: offset), !IDEVimCharacters.isWord(unit) {
            offset += 1
        }
        if offset >= end {
            offset = cursor
            while offset < end, let unit = buffer.unit(at: offset), IDEVimCharacters.isBlank(unit) {
                offset += 1
            }
        }
        guard offset < end, let first = buffer.unit(at: offset) else { return nil }
        let wordKind = IDEVimCharacters.kind(first, bigWord: false)
        var start = offset
        while start > lineStart, let unit = buffer.unit(at: start - 1), IDEVimCharacters.kind(unit, bigWord: false) == wordKind {
            start -= 1
        }
        var stop = offset
        while stop < end, let unit = buffer.unit(at: stop), IDEVimCharacters.kind(unit, bigWord: false) == wordKind {
            stop += 1
        }
        let range = NSRange(location: start, length: stop - start)
        return (buffer.text(in: range), range)
    }

    // MARK: - Characters and pairs

    private static func findCharacter(
        _ character: Character,
        forward: Bool,
        till: Bool,
        times: Int,
        from cursor: Int,
        in buffer: IDEVimBuffer,
        repeating: Bool
    ) -> Int? {
        let row = buffer.row(at: cursor)
        let start = buffer.lineStart(row)
        let end = buffer.lineContentEnd(row)
        let units = Array(String(character).utf16)
        guard !units.isEmpty else { return nil }
        func matches(at offset: Int) -> Bool {
            guard offset >= start, offset + units.count <= end else { return false }
            for (index, unit) in units.enumerated() where buffer.unit(at: offset + index) != unit {
                return false
            }
            return true
        }
        var offset = cursor
        // `;` after `t` must not stick on the character it stopped before.
        if repeating, till {
            offset = forward ? offset + 1 : offset - 1
        }
        var found = 0
        while found < times {
            offset = forward ? offset + 1 : offset - 1
            guard offset >= start, offset < end else { return nil }
            if matches(at: offset) { found += 1 }
        }
        if till {
            return forward ? offset - 1 : offset + 1
        }
        return offset
    }

    private static let pairs: [UInt16: (partner: UInt16, opens: Bool)] = [
        0x28: (0x29, true), 0x29: (0x28, false),
        0x5B: (0x5D, true), 0x5D: (0x5B, false),
        0x7B: (0x7D, true), 0x7D: (0x7B, false),
    ]

    /// How far `%` and the bracket text objects look for a partner, in UTF-16 units.
    static let pairScanLimit = 2_000_000

    /// `%`: the partner of the first bracket at or after the cursor on its line.
    static func matchingPair(from cursor: Int, in buffer: IDEVimBuffer) -> Int? {
        let row = buffer.row(at: cursor)
        let end = buffer.lineContentEnd(row)
        var offset = cursor
        while offset < end, let unit = buffer.unit(at: offset), pairs[unit] == nil {
            offset += 1
        }
        guard offset < end, let unit = buffer.unit(at: offset), let pair = pairs[unit] else { return nil }
        return scanForPartner(of: unit, partner: pair.partner, from: offset, forward: pair.opens, in: buffer)
    }

    /// Scans from the bracket at `offset` for the one that balances it.
    static func scanForPartner(of unit: UInt16, partner: UInt16, from offset: Int, forward: Bool, in buffer: IDEVimBuffer) -> Int? {
        var depth = 0
        var position = offset
        var scanned = 0
        while scanned < pairScanLimit {
            position += forward ? 1 : -1
            scanned += 1
            guard let current = buffer.unit(at: position) else { return nil }
            if current == unit {
                depth += 1
            } else if current == partner {
                if depth == 0 { return position }
                depth -= 1
            }
        }
        return nil
    }

    // MARK: - Search

    static func search(
        _ pattern: String,
        forward: Bool,
        times: Int,
        from cursor: Int,
        in buffer: IDEVimBuffer,
        context: IDEVimMotionContext,
        caseSensitive: Bool? = nil
    ) -> Int? {
        let converted = IDEVimRegex.pattern(from: pattern)
        let icu = converted.icu
        let sensitive = caseSensitive ?? converted.caseSensitive ?? context.searchIsCaseSensitive(pattern)
        var offset = cursor
        for _ in 0..<times {
            if let found = buffer.find(pattern: icu, caseSensitive: sensitive, startGroup: converted.startGroup, from: offset, forward: forward) {
                offset = found.location
            } else {
                let wrapStart = forward ? -1 : buffer.length + 1
                guard let wrapped = buffer.find(pattern: icu, caseSensitive: sensitive, startGroup: converted.startGroup, from: wrapStart, forward: forward) else {
                    context.noteSearchMessage("Pattern not found: \(pattern)")
                    return nil
                }
                context.noteSearchMessage(forward ? "Search hit BOTTOM, continuing at TOP" : "Search hit TOP, continuing at BOTTOM")
                offset = wrapped.location
            }
        }
        return offset
    }
}
