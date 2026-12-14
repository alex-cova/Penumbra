import Foundation

/// A text object: `iw`, `a"`, `i(`, `it`, `ap` and the rest. `inner` is the `i` form.
struct IDEVimTextObject: Equatable {
    enum Kind: Equatable {
        case word(big: Bool)
        case sentence
        case paragraph
        case quote(Character)
        case pair(open: Character, close: Character)
        case tag
        /// `ia` / `aa`: one argument of a call or one item of a list, between commas or brackets.
        case argument
        /// `ii` / `ai` / `aI`: the rows indented at least as far as the cursor's; `ai` adds the
        /// row above, `aI` the rows above and below (the lines that usually open and close the
        /// block).
        case indent(above: Bool, below: Bool)
    }

    var kind: Kind
    var inner: Bool

    /// The object for the key after `i` or `a`, or nil when there is none.
    init?(key: Character, inner: Bool) {
        self.inner = inner
        switch key {
        case "w": kind = .word(big: false)
        case "W": kind = .word(big: true)
        case "s": kind = .sentence
        case "p": kind = .paragraph
        case "\"", "'", "`": kind = .quote(key)
        case "(", ")", "b": kind = .pair(open: "(", close: ")")
        case "[", "]": kind = .pair(open: "[", close: "]")
        case "{", "}", "B": kind = .pair(open: "{", close: "}")
        case "<", ">": kind = .pair(open: "<", close: ">")
        case "t": kind = .tag
        case "a": kind = .argument
        case "i": kind = .indent(above: !inner, below: false)
        case "I": kind = .indent(above: !inner, below: !inner)
        default: return nil
        }
    }
}

/// What a text object selects.
struct IDEVimObjectRange: Equatable {
    var range: NSRange
    var linewise: Bool
}

@MainActor
enum IDEVimTextObjects {
    /// The range of `object` around `cursor`, grown `count` times where that means something
    /// (`2aw`, `2i(`). `selection` is the visual selection, so `iw` in visual mode extends it.
    static func range(
        of object: IDEVimTextObject,
        at cursor: Int,
        count: Int,
        in buffer: IDEVimBuffer
    ) -> IDEVimObjectRange? {
        switch object.kind {
        case .word(let big):
            return word(at: cursor, big: big, inner: object.inner, count: max(1, count), in: buffer)
        case .sentence:
            return sentence(at: cursor, inner: object.inner, in: buffer)
        case .paragraph:
            return paragraph(at: cursor, inner: object.inner, count: max(1, count), in: buffer)
        case .quote(let quote):
            return self.quote(quote, at: cursor, inner: object.inner, in: buffer)
        case .pair(let open, let close):
            return pair(open: open, close: close, at: cursor, inner: object.inner, count: max(1, count), in: buffer)
        case .tag:
            return tag(at: cursor, inner: object.inner, count: max(1, count), in: buffer)
        case .argument:
            return argument(at: cursor, inner: object.inner, in: buffer)
        case .indent(let above, let below):
            return indent(at: cursor, above: above, below: below, in: buffer)
        }
    }

    // MARK: - Words

    private static func kind(_ offset: Int, big: Bool, in buffer: IDEVimBuffer) -> Int {
        buffer.unit(at: offset).map { IDEVimCharacters.kind($0, bigWord: big) } ?? -1
    }

    /// `iw` takes the word or the run of blanks under the cursor; `aw` adds the blanks after it
    /// (or, when there are none, before it). Neither crosses a line.
    static func word(at cursor: Int, big: Bool, inner: Bool, count: Int, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        let row = buffer.row(at: cursor)
        let lineStart = buffer.lineStart(row)
        let lineEnd = buffer.lineContentEnd(row)
        guard lineEnd > lineStart else {
            return IDEVimObjectRange(range: NSRange(location: lineStart, length: 0), linewise: false)
        }
        let position = min(cursor, lineEnd - 1)
        func run(from start: Int) -> NSRange {
            let runKind = kind(start, big: big, in: buffer)
            var low = start
            while low > lineStart, kind(low - 1, big: big, in: buffer) == runKind { low -= 1 }
            var high = start + 1
            while high < lineEnd, kind(high, big: big, in: buffer) == runKind { high += 1 }
            return NSRange(location: low, length: high - low)
        }
        var range = run(from: position)
        var pieces = 1
        let startedOnBlank = kind(position, big: big, in: buffer) == 0
        if !inner {
            if startedOnBlank {
                // `aw` on blanks: the blanks and the word after them.
                if NSMaxRange(range) < lineEnd {
                    range = NSUnionRange(range, run(from: NSMaxRange(range)))
                }
            } else if NSMaxRange(range) < lineEnd, kind(NSMaxRange(range), big: big, in: buffer) == 0 {
                range = NSUnionRange(range, run(from: NSMaxRange(range)))
            } else if range.location > lineStart, kind(range.location - 1, big: big, in: buffer) == 0 {
                range = NSUnionRange(range, run(from: range.location - 1))
            }
        }
        while pieces < count, NSMaxRange(range) < lineEnd {
            let next = run(from: NSMaxRange(range))
            range = NSUnionRange(range, next)
            if !inner, kind(next.location, big: big, in: buffer) != 0, NSMaxRange(range) < lineEnd,
               kind(NSMaxRange(range), big: big, in: buffer) == 0 {
                range = NSUnionRange(range, run(from: NSMaxRange(range)))
            }
            pieces += 1
        }
        return IDEVimObjectRange(range: range, linewise: false)
    }

    // MARK: - Sentences and paragraphs

    /// A sentence ends at `.`, `!` or `?` followed by a blank or the line's end. Kept within the
    /// paragraph; good enough for prose in comments and Markdown.
    static func sentence(at cursor: Int, inner: Bool, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        let paragraph = paragraph(at: cursor, inner: true, count: 1, in: buffer)?.range
            ?? buffer.lineContentRange(buffer.row(at: cursor))
        let text = buffer.text(in: paragraph) as NSString
        let local = cursor - paragraph.location
        var start = 0
        var index = 0
        var sentences: [NSRange] = []
        while index < text.length {
            let unit = text.character(at: index)
            if unit == 0x2E || unit == 0x21 || unit == 0x3F {
                let next = index + 1
                if next >= text.length || IDEVimCharacters.isBlank(text.character(at: next)) || IDEVimCharacters.isLineBreak(text.character(at: next)) {
                    var stop = next
                    while stop < text.length, IDEVimCharacters.isBlank(text.character(at: stop)) || IDEVimCharacters.isLineBreak(text.character(at: stop)) {
                        stop += 1
                    }
                    sentences.append(NSRange(location: start, length: (inner ? next : stop) - start))
                    start = stop
                    index = stop
                    continue
                }
            }
            index += 1
        }
        if start < text.length {
            sentences.append(NSRange(location: start, length: text.length - start))
        }
        guard let found = sentences.first(where: { local >= $0.location && local < $0.location + max($0.length, 1) }) ?? sentences.last else {
            return nil
        }
        return IDEVimObjectRange(range: NSRange(location: paragraph.location + found.location, length: found.length), linewise: false)
    }

    /// `ip` is the run of lines like the cursor's (all blank or all not); `ap` adds the blank
    /// lines after it. Both are linewise.
    static func paragraph(at cursor: Int, inner: Bool, count: Int, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        let row = buffer.row(at: cursor)
        let blank = isBlankRow(row, in: buffer)
        var first = row
        while first > 0, isBlankRow(first - 1, in: buffer) == blank { first -= 1 }
        var last = row
        var runs = 1
        func extendRun() {
            let runBlank = isBlankRow(last, in: buffer)
            while last < buffer.lastRow, isBlankRow(last + 1, in: buffer) == runBlank { last += 1 }
        }
        extendRun()
        if !inner, last < buffer.lastRow {
            last += 1
            extendRun()
        }
        while runs < count, last < buffer.lastRow {
            last += 1
            extendRun()
            if !inner, last < buffer.lastRow {
                last += 1
                extendRun()
            }
            runs += 1
        }
        let start = buffer.lineStart(first)
        let end = buffer.lineEnd(last)
        return IDEVimObjectRange(range: NSRange(location: start, length: end - start), linewise: true)
    }

    private static func isBlankRow(_ row: Int, in buffer: IDEVimBuffer) -> Bool {
        buffer.firstNonBlank(row) == buffer.lineContentEnd(row)
    }

    // MARK: - Quotes

    /// Quotes pair up from the line's start, so the cursor between the second and third quote is
    /// outside a string. With the cursor before the first quote, the first string on the line is
    /// taken. `a"` takes the trailing blanks (or leading ones when there are none after).
    static func quote(_ quote: Character, at cursor: Int, inner: Bool, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        guard let quoteUnit = String(quote).utf16.first else { return nil }
        let row = buffer.row(at: cursor)
        let lineStart = buffer.lineStart(row)
        let lineEnd = buffer.lineContentEnd(row)
        var positions: [Int] = []
        var offset = lineStart
        while offset < lineEnd {
            if buffer.unit(at: offset) == quoteUnit {
                let escaped = offset > lineStart && buffer.unit(at: offset - 1) == 0x5C
                if !escaped { positions.append(offset) }
            }
            offset += 1
        }
        var pair: (Int, Int)?
        var index = 0
        while index + 1 < positions.count {
            let open = positions[index]
            let close = positions[index + 1]
            if cursor >= open && cursor <= close {
                pair = (open, close)
                break
            }
            index += 2
        }
        if pair == nil {
            // Cursor not inside a pair: the next string after the cursor.
            index = 0
            while index + 1 < positions.count {
                if positions[index] > cursor {
                    pair = (positions[index], positions[index + 1])
                    break
                }
                index += 2
            }
        }
        guard let (open, close) = pair else { return nil }
        if inner {
            return IDEVimObjectRange(range: NSRange(location: open + 1, length: close - open - 1), linewise: false)
        }
        var start = open
        var end = close + 1
        var trailing = end
        while trailing < lineEnd, let unit = buffer.unit(at: trailing), IDEVimCharacters.isBlank(unit) { trailing += 1 }
        if trailing > end {
            end = trailing
        } else {
            while start > lineStart, let unit = buffer.unit(at: start - 1), IDEVimCharacters.isBlank(unit) { start -= 1 }
        }
        return IDEVimObjectRange(range: NSRange(location: start, length: end - start), linewise: false)
    }

    // MARK: - Brackets

    /// The `count`-th pair of `open`/`close` around the cursor (a bracket under the cursor counts
    /// as inside). `i(` on a pair whose contents start and end on their own lines takes just those
    /// lines, as Vim does.
    static func pair(open: Character, close: Character, at cursor: Int, inner: Bool, count: Int, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        guard let openUnit = String(open).utf16.first, let closeUnit = String(close).utf16.first else { return nil }
        var start = cursor
        var levels = 0
        // Find the opener that encloses the cursor, `count` levels out.
        if buffer.unit(at: cursor) == openUnit {
            levels = 1
        } else if buffer.unit(at: cursor) == closeUnit {
            guard let opener = IDEVimMotions.scanForPartner(of: closeUnit, partner: openUnit, from: cursor, forward: false, in: buffer) else {
                return nil
            }
            start = opener
            levels = 1
        }
        while levels < count {
            guard let opener = IDEVimMotions.scanForPartner(of: closeUnit, partner: openUnit, from: start, forward: false, in: buffer) else {
                return nil
            }
            start = opener
            levels += 1
        }
        guard let end = IDEVimMotions.scanForPartner(of: openUnit, partner: closeUnit, from: start, forward: true, in: buffer) else {
            return nil
        }
        if !inner {
            return IDEVimObjectRange(range: NSRange(location: start, length: end - start + 1), linewise: false)
        }
        var innerStart = start + 1
        var innerEnd = end
        // Contents on lines of their own: leave the brackets' lines alone.
        let openRow = buffer.row(at: start)
        let closeRow = buffer.row(at: end)
        if closeRow > openRow + 1,
           innerStart == buffer.lineContentEnd(openRow),
           buffer.firstNonBlank(closeRow) == end {
            innerStart = buffer.lineStart(openRow + 1)
            innerEnd = buffer.lineEnd(closeRow - 1)
            return IDEVimObjectRange(range: NSRange(location: innerStart, length: innerEnd - innerStart), linewise: true)
        }
        if closeRow > openRow, innerStart == buffer.lineContentEnd(openRow) {
            innerStart = buffer.lineStart(openRow + 1)
        }
        innerEnd = max(innerEnd, innerStart)
        return IDEVimObjectRange(range: NSRange(location: innerStart, length: innerEnd - innerStart), linewise: false)
    }

    // MARK: - Tags

    /// `it` / `at`: the innermost XML or HTML element around the cursor, `count` levels out.
    /// Tags are matched by name with a simple scan (no parsing of comments or attributes that
    /// contain `>`), which covers ordinary markup.
    static func tag(at cursor: Int, inner: Bool, count: Int, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        let windowStart = max(0, cursor - 200_000)
        let windowEnd = min(buffer.length, cursor + 200_000)
        let text = buffer.text(in: NSRange(location: windowStart, length: windowEnd - windowStart)) as NSString
        guard let regex = try? NSRegularExpression(pattern: "<(/?)([A-Za-z][\\w:.-]*)[^<>]*?(/?)>") else { return nil }
        struct Element { var openRange: NSRange; var closeRange: NSRange }
        var stack: [(name: String, range: NSRange)] = []
        var elements: [Element] = []
        for match in regex.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            let isClose = match.range(at: 1).length > 0
            let selfClosing = match.range(at: 3).length > 0
            let name = text.substring(with: match.range(at: 2)).lowercased()
            if selfClosing { continue }
            if isClose {
                if let index = stack.lastIndex(where: { $0.name == name }) {
                    let open = stack[index]
                    stack.removeSubrange(index...)
                    elements.append(Element(openRange: open.range, closeRange: match.range))
                }
            } else {
                stack.append((name, match.range))
            }
        }
        let local = cursor - windowStart
        let enclosing = elements
            .filter { $0.openRange.location <= local && NSMaxRange($0.closeRange) > local }
            .sorted { NSMaxRange($0.closeRange) - $0.openRange.location < NSMaxRange($1.closeRange) - $1.openRange.location }
        guard enclosing.count >= count else { return nil }
        let element = enclosing[count - 1]
        let range: NSRange
        if inner {
            let start = NSMaxRange(element.openRange)
            range = NSRange(location: windowStart + start, length: element.closeRange.location - start)
        } else {
            range = NSRange(location: windowStart + element.openRange.location, length: NSMaxRange(element.closeRange) - element.openRange.location)
        }
        return IDEVimObjectRange(range: range, linewise: false)
    }

    // MARK: - Arguments

    private static let openers: Set<UInt16> = [0x28, 0x5B, 0x7B]   // ( [ {
    private static let closers: Set<UInt16> = [0x29, 0x5D, 0x7D]   // ) ] }
    private static let comma: UInt16 = 0x2C

    /// `ia` is the argument under the cursor without the blanks around it; `aa` adds the comma
    /// after it and the blanks after that, or, for the last argument, the comma before it.
    /// Brackets nested inside the argument are skipped; strings aren't parsed, so a comma or a
    /// bracket inside a string literal counts.
    static func argument(at cursor: Int, inner: Bool, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        guard buffer.length > 0 else { return nil }
        let position = min(cursor, buffer.length - 1)
        guard let here = buffer.unit(at: position) else { return nil }

        // The left boundary: the opener or comma before the argument.
        var left: Int?
        if openers.contains(here) {
            left = position
        } else {
            var depth = 0
            var index = (here == comma || closers.contains(here)) ? position - 1 : position
            while index >= 0, let unit = buffer.unit(at: index) {
                if closers.contains(unit) {
                    depth += 1
                } else if openers.contains(unit) {
                    if depth == 0 { left = index; break }
                    depth -= 1
                } else if unit == comma, depth == 0 {
                    left = index
                    break
                }
                index -= 1
            }
        }
        guard let left else { return nil }

        // The right boundary: the comma or closer after it.
        var right: Int?
        var depth = 0
        var index = left + 1
        while index < buffer.length, let unit = buffer.unit(at: index) {
            if openers.contains(unit) {
                depth += 1
            } else if closers.contains(unit) {
                if depth == 0 { right = index; break }
                depth -= 1
            } else if unit == comma, depth == 0 {
                right = index
                break
            }
            index += 1
        }
        guard let right else { return nil }

        func isSpace(_ offset: Int) -> Bool {
            guard let unit = buffer.unit(at: offset) else { return false }
            return IDEVimCharacters.isBlank(unit) || IDEVimCharacters.isLineBreak(unit)
        }
        var start = left + 1
        var end = right
        while start < end, isSpace(start) { start += 1 }
        while end > start, isSpace(end - 1) { end -= 1 }
        if inner || start == end {
            return IDEVimObjectRange(range: NSRange(location: start, length: end - start), linewise: false)
        }
        if buffer.unit(at: right) == comma {
            // `aa` on an argument followed by another: through the comma and the blanks after it.
            var stop = right + 1
            while stop < buffer.length, let unit = buffer.unit(at: stop), IDEVimCharacters.isBlank(unit) { stop += 1 }
            return IDEVimObjectRange(range: NSRange(location: start, length: stop - start), linewise: false)
        }
        if buffer.unit(at: left) == comma {
            // The last argument: from the comma before it.
            return IDEVimObjectRange(range: NSRange(location: left, length: end - left), linewise: false)
        }
        return IDEVimObjectRange(range: NSRange(location: start, length: end - start), linewise: false)
    }

    // MARK: - Indentation

    /// How far the row is indented, in columns; nil for a blank row.
    private static func indentWidth(_ row: Int, in buffer: IDEVimBuffer) -> Int? {
        let start = buffer.lineStart(row)
        let end = buffer.lineContentEnd(row)
        var width = 0
        var offset = start
        while offset < end, let unit = buffer.unit(at: offset) {
            if unit == 0x09 {
                let tab = max(1, buffer.tabWidth)
                width += tab - width % tab
            } else if unit == 0x20 {
                width += 1
            } else {
                return width
            }
            offset += 1
        }
        return nil
    }

    /// The rows around the cursor's that are indented at least as far as it (blank rows inside
    /// count, blank rows at the end don't), plus the row above and below when asked for.
    static func indent(at cursor: Int, above: Bool, below: Bool, in buffer: IDEVimBuffer) -> IDEVimObjectRange? {
        let lastRow = buffer.lineCount - 1
        var row = buffer.row(at: cursor)
        // On a blank row, go by the next row that has text (or the one before).
        var probe = row
        while probe <= lastRow, indentWidth(probe, in: buffer) == nil { probe += 1 }
        if probe > lastRow {
            probe = row
            while probe >= 0, indentWidth(probe, in: buffer) == nil { probe -= 1 }
            guard probe >= 0 else { return nil }
        }
        row = probe
        guard let level = indentWidth(row, in: buffer) else { return nil }
        func inside(_ candidate: Int) -> Bool {
            guard let width = indentWidth(candidate, in: buffer) else { return true }
            return width >= level
        }
        var first = row
        while first > 0, inside(first - 1) { first -= 1 }
        var last = row
        while last < lastRow, inside(last + 1) { last += 1 }
        // Blank rows at either end aren't part of the block.
        while first < row, indentWidth(first, in: buffer) == nil { first += 1 }
        while last > row, indentWidth(last, in: buffer) == nil { last -= 1 }
        if above, first > 0 { first -= 1 }
        if below, last < lastRow { last += 1 }
        let start = buffer.lineStart(first)
        return IDEVimObjectRange(range: NSRange(location: start, length: buffer.lineEnd(last) - start), linewise: true)
    }
}
