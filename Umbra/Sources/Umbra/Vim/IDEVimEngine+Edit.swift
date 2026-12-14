import Foundation

/// What an operator acts on: characters, whole rows, or a block (one range per row).
struct IDEVimSpan: Equatable {
    var range: NSRange
    var rows: ClosedRange<Int>?
    var block: [NSRange]?
}

extension IDEVimEngine {
    // MARK: - Spans

    func linesSpan(_ rows: ClosedRange<Int>) -> IDEVimSpan {
        let start = buffer.lineStart(rows.lowerBound)
        return IDEVimSpan(range: NSRange(location: start, length: buffer.lineEnd(rows.upperBound) - start), rows: rows)
    }

    func rows(of span: IDEVimSpan) -> ClosedRange<Int> {
        if let rows = span.rows { return rows }
        let first = buffer.row(at: span.range.location)
        let last = buffer.row(at: max(span.range.location, NSMaxRange(span.range) - 1))
        return first...max(first, last)
    }

    func motionSpan(_ motion: IDEVimMotion, from: Int, target: IDEVimMotionTarget) -> IDEVimSpan {
        if target.linewise {
            let a = buffer.row(at: from)
            let b = buffer.row(at: target.offset)
            return linesSpan(min(a, b)...max(a, b))
        }
        let start = min(from, target.offset)
        var end = max(from, target.offset)
        if target.inclusive, end < buffer.lineContentEnd(buffer.row(at: end)) {
            end = min(buffer.length, buffer.nextCharacter(after: end))
        }
        let startRow = buffer.row(at: start)
        let endRow = buffer.row(at: end)
        if case .wordForward = motion, endRow > startRow {
            // `dw` on a line's last word stops at that line's end, not at the next line's first word.
            if end <= buffer.firstNonBlank(endRow) {
                end = max(start, buffer.lineContentEnd(endRow - 1))
            }
        } else if !target.inclusive, end > start, endRow > startRow, end == buffer.lineStart(endRow) {
            // An exclusive motion that ends at a line's start stops at the end of the line before,
            // and from at or before the first non-blank it takes whole lines (`d}` from a line's start).
            if start <= buffer.firstNonBlank(startRow) {
                return linesSpan(startRow...(endRow - 1))
            }
            end = buffer.lineContentEnd(endRow - 1)
        }
        return IDEVimSpan(range: NSRange(location: start, length: max(0, end - start)))
    }

    /// `cw`: from inside a word, to that word's end (not the next word's start); on blanks, just
    /// the blanks.
    func changeWordSpan(from: Int, big: Bool, count: Int?) -> IDEVimSpan? {
        guard let unit = buffer.unit(at: from), !IDEVimCharacters.isLineBreak(unit) else { return nil }
        let row = buffer.row(at: from)
        let lineEnd = buffer.lineContentEnd(row)
        func kind(_ offset: Int) -> Int {
            buffer.unit(at: offset).map { IDEVimCharacters.kind($0, bigWord: big) } ?? -1
        }
        if IDEVimCharacters.isBlank(unit), (count ?? 1) == 1 {
            var end = from
            while end < lineEnd, kind(end) == 0 { end += 1 }
            return IDEVimSpan(range: NSRange(location: from, length: end - from))
        }
        var end = from
        for index in 0..<max(1, count ?? 1) {
            let next = buffer.nextCharacter(after: end)
            let atEndOfRun = next >= lineEnd || kind(next) != kind(end)
            if index > 0 || !atEndOfRun {
                guard let wordEnd = IDEVimMotions.wordEnd(from: end, big: big, in: buffer) else { break }
                end = wordEnd
            }
        }
        let stop = min(buffer.length, buffer.nextCharacter(after: end))
        return IDEVimSpan(range: NSRange(location: from, length: stop - from))
    }

    /// The visual selection as a span. `linewise` forces whole rows (`X`, `Y`, `>`).
    func visualSpan(linewise: Bool) -> IDEVimSpan? {
        guard case .visual(let kind) = mode else { return nil }
        if linewise || kind == .line {
            return linesSpan(visualRows())
        }
        if kind == .block {
            let ranges = blockRanges()
            let first = ranges.first ?? NSRange(location: visualHead, length: 0)
            let last = ranges.last ?? first
            return IDEVimSpan(range: NSRange(location: first.location, length: NSMaxRange(last) - first.location), rows: nil, block: ranges)
        }
        let low = min(visualAnchor, visualHead)
        let high = max(visualAnchor, visualHead)
        let end = min(buffer.length, buffer.nextCharacter(after: high))
        return IDEVimSpan(range: NSRange(location: low, length: max(0, end - low)))
    }

    func register(for span: IDEVimSpan) -> IDEVimRegister {
        if let block = span.block {
            return IDEVimRegister(text: block.map { buffer.text(in: $0) }.joined(separator: "\n"), kind: .blockwise)
        }
        if span.rows != nil {
            var text = buffer.text(in: span.range)
            if !text.hasSuffix("\n"), !text.hasSuffix("\r") { text += "\n" }
            return IDEVimRegister(text: text, kind: .linewise)
        }
        return IDEVimRegister(text: buffer.text(in: span.range), kind: .characterwise)
    }

    // MARK: - Operators

    func operate(_ op: IDEVimOperator, _ target: IDEVimOperatorTarget, command: IDEVimCommand) {
        let from = buffer.cursor
        let count = command.count
        var levels = 1
        let span: IDEVimSpan
        switch target {
        case .lines:
            let row = buffer.row(at: from)
            span = linesSpan(row...min(buffer.lastRow, row + max(1, count ?? 1) - 1))
        case .visualRepeat(let kind, let lines, let columns):
            let row = buffer.row(at: from)
            if kind == .line || lines > 1 {
                span = linesSpan(row...min(buffer.lastRow, row + max(1, lines) - 1))
            } else {
                let end = min(buffer.lineContentEnd(row), from + max(1, columns))
                span = IDEVimSpan(range: NSRange(location: from, length: max(0, end - from)))
            }
            if op == .indent || op == .outdent { levels = max(1, count ?? 1) }
        case .searchMatch(let forward):
            guard let match = searchMatch(forward: forward, from: from, extending: false), match.length > 0 else { return }
            span = IDEVimSpan(range: match)
        case .object(let object):
            guard let found = IDEVimTextObjects.range(of: object, at: from, count: count ?? 1, in: buffer) else { return }
            if found.linewise {
                let first = buffer.row(at: found.range.location)
                let last = buffer.row(at: max(found.range.location, NSMaxRange(found.range) - 1))
                if found.range.length == 0 { return }
                span = linesSpan(first...max(first, last))
            } else {
                span = IDEVimSpan(range: found.range)
            }
        case .motion(let motion):
            if op == .change, case .wordForward(let big) = motion {
                guard let changeSpan = changeWordSpan(from: from, big: big, count: count) else {
                    enterInsertForChange(at: from, command: command)
                    return
                }
                span = changeSpan
                break
            }
            guard let target = IDEVimMotions.resolve(motion, from: from, count: count, in: buffer, context: self) else {
                // `s` on an empty line still starts inserting.
                if op == .change, motion == .right { enterInsertForChange(at: from, command: command) }
                return
            }
            if motion.isJump { setMark("'", at: from) }
            span = motionSpan(motion, from: from, target: target)
        }
        applyOperator(op, span: span, command: command, levels: levels, cursorBefore: from)
    }

    private func enterInsertForChange(at offset: Int, command: IDEVimCommand) {
        buffer.beginUndoStep()
        enterInsert(at: offset, command: command, kind: nil, count: 1, openStep: false)
    }

    func visualOperate(_ op: IDEVimOperator, linewise: Bool, command: IDEVimCommand) {
        guard case .visual(let kind) = mode, let span = visualSpan(linewise: linewise) else { return }
        let rows = visualRows()
        let low = min(visualAnchor, visualHead)
        let repeatKind: IDEVimVisualKind = linewise ? .line : kind
        let columns: Int
        if let block = span.block {
            columns = block.map(\.length).max() ?? 0
        } else {
            columns = span.range.length
        }
        let indents = op == .indent || op == .outdent
        let repeatCommand = IDEVimCommand(
            register: command.register,
            count: indents ? command.count : nil,
            action: .operate(op, .visualRepeat(kind: repeatKind, lines: rows.count, columns: columns))
        )
        lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
        mode = .normal
        let levels = indents ? max(1, command.count ?? 1) : 1
        applyOperator(op, span: span, command: repeatCommand, levels: levels, cursorBefore: low)
    }

    func applyOperator(_ op: IDEVimOperator, span: IDEVimSpan, command: IDEVimCommand, levels: Int, cursorBefore: Int) {
        let name = command.register
        let spanEnd = max(span.range.location, NSMaxRange(span.range) - 1)
        switch op {
        case .yank:
            registers.storeYank(register(for: span), into: name)
            setMark("[", at: span.range.location)
            setMark("]", at: spanEnd)
            if let rows = span.rows {
                let row = buffer.row(at: cursorBefore)
                if rows.lowerBound < row {
                    setCursor(buffer.offset(row: rows.lowerBound, column: buffer.column(of: cursorBefore)))
                } else {
                    setCursor(cursorBefore)
                }
                if rows.count > 2 { setMessage("\(rows.count) lines yanked") }
            } else if let block = span.block {
                setCursor(block.first?.location ?? cursorBefore)
            } else {
                setCursor(span.range.location)
            }
        case .delete:
            registers.storeDelete(register(for: span), into: name)
            delete(span)
            if let rows = span.rows, rows.count > 2 { setMessage("\(rows.count) fewer lines") }
            recordChange(command)
        case .change:
            buffer.beginUndoStep()
            registers.storeDelete(register(for: span), into: name)
            if let rows = span.rows {
                let indent = buffer.indentation(rows.lowerBound)
                let start = buffer.lineStart(rows.lowerBound)
                buffer.replace(NSRange(location: start, length: buffer.lineContentEnd(rows.upperBound) - start), with: indent)
                enterInsert(at: start + (indent as NSString).length, command: command, kind: nil, count: 1, openStep: false)
            } else if let block = span.block {
                buffer.replace(block.map { (range: $0, text: "") })
                var removed = 0
                var carets: [NSRange] = []
                for range in block.sorted(by: { $0.location < $1.location }) {
                    carets.append(NSRange(location: range.location - removed, length: 0))
                    removed += range.length
                }
                setSelectionsRaw(carets)
                enterInsert(at: carets.first?.location ?? span.range.location, command: nil, kind: nil, count: 1, openStep: false, multiCaret: carets.count > 1)
            } else {
                buffer.replace(span.range, with: "")
                enterInsert(at: span.range.location, command: command, kind: nil, count: 1, openStep: false)
            }
        case .indent, .outdent:
            let rows = rows(of: span)
            shift(rows: rows, levels: levels, outdent: op == .outdent)
            setCursor(buffer.firstNonBlank(rows.lowerBound))
            recordChange(command)
        case .reindent:
            let rows = rows(of: span)
            buffer.reindent(rows: rows)
            setCursor(buffer.firstNonBlank(min(rows.lowerBound, buffer.lastRow)))
            recordChange(command)
        case .lowercase, .uppercase, .toggleCase:
            let ranges = span.block ?? [span.range]
            buffer.replace(ranges.map { (range: $0, text: transformCase(buffer.text(in: $0), op)) })
            if span.rows != nil {
                setCursor(buffer.firstNonBlank(rows(of: span).lowerBound))
            } else {
                setCursor(ranges.first?.location ?? cursorBefore)
            }
            recordChange(command)
        case .comment:
            commentRows(rows(of: span))
            recordChange(command)
        case .surround(let character):
            surround(span, with: character)
            recordChange(command)
        }
    }

    func delete(_ span: IDEVimSpan) {
        if let rows = span.rows {
            var start = buffer.lineStart(rows.lowerBound)
            let end = buffer.lineEnd(rows.upperBound)
            if end == buffer.lineContentEnd(rows.upperBound), rows.lowerBound > 0 {
                // The last line has no line break of its own: take the one before it.
                start = buffer.lineContentEnd(rows.lowerBound - 1)
            }
            buffer.replace(NSRange(location: start, length: end - start), with: "")
            let row = min(rows.lowerBound, buffer.lastRow)
            setCursor(buffer.firstNonBlank(row))
        } else if let block = span.block {
            buffer.replace(block.map { (range: $0, text: "") })
            setCursor(block.first?.location ?? span.range.location)
        } else {
            buffer.replace(span.range, with: "")
            setCursor(span.range.location)
        }
        setMark("[", at: buffer.cursor)
        setMark(".", at: buffer.cursor)
    }

    func transformCase(_ text: String, _ op: IDEVimOperator) -> String {
        switch op {
        case .lowercase: return text.lowercased()
        case .uppercase: return text.uppercased()
        default:
            return String(text.map { character -> String in
                let lower = character.lowercased()
                return lower == String(character) ? character.uppercased() : lower
            }.joined())
        }
    }

    /// Indents or outdents rows by `levels` indent units. Blank rows aren't indented.
    func shift(rows: ClosedRange<Int>, levels: Int, outdent: Bool) {
        let unit = buffer.indentUnit
        let unitWidth = unit == "\t" ? 4 : max(1, (unit as NSString).length)
        var edits: [(range: NSRange, text: String)] = []
        for row in rows {
            let start = buffer.lineStart(row)
            if outdent {
                let end = buffer.lineContentEnd(row)
                var offset = start
                var remaining = levels * unitWidth
                while offset < end, remaining > 0, let character = buffer.unit(at: offset), IDEVimCharacters.isBlank(character) {
                    remaining -= character == 0x09 ? unitWidth : 1
                    offset += 1
                }
                if offset > start { edits.append((NSRange(location: start, length: offset - start), "")) }
            } else {
                guard !buffer.isEmptyRow(row) else { continue }
                edits.append((NSRange(location: start, length: 0), String(repeating: unit, count: levels)))
            }
        }
        if !edits.isEmpty { buffer.replace(edits) }
    }

    // MARK: - Paste

    func paste(after: Bool, cursorAfter: Bool, register name: Character?, count: Int?) {
        guard let register = registers.read(name), !register.text.isEmpty else {
            setMessage("Nothing in register \(name.map(String.init) ?? "\"")")
            return
        }
        let times = max(1, count ?? 1)
        let from = buffer.cursor
        let row = buffer.row(at: from)
        buffer.performEditGroup {
            switch register.kind {
            case .characterwise:
                let text = String(repeating: register.text, count: times)
                let at = after && !buffer.isEmptyRow(row) ? min(buffer.lineContentEnd(row), buffer.nextCharacter(after: from)) : from
                buffer.replace(NSRange(location: at, length: 0), with: text)
                let length = (text as NSString).length
                setMark("[", at: at)
                setMark("]", at: at + length - 1)
                if cursorAfter {
                    setSelectionsRaw([NSRange(location: at + length, length: 0)])
                    setCursor(at + length)
                } else if text.contains("\n") {
                    setCursor(at)
                } else {
                    setCursor(buffer.previousCharacter(before: at + length))
                }
            case .linewise:
                var text = register.text
                if !text.hasSuffix("\n") { text += "\n" }
                text = String(repeating: text, count: times)
                let start: Int
                if after {
                    if buffer.lineEnd(row) == buffer.lineContentEnd(row) {
                        // The last line has no line break: add one before the pasted lines.
                        let at = buffer.lineContentEnd(row)
                        buffer.replace(NSRange(location: at, length: 0), with: "\n" + String(text.dropLast()))
                        start = at + 1
                    } else {
                        start = buffer.lineEnd(row)
                        buffer.replace(NSRange(location: start, length: 0), with: text)
                    }
                } else {
                    start = buffer.lineStart(row)
                    buffer.replace(NSRange(location: start, length: 0), with: text)
                }
                let firstRow = buffer.row(at: start)
                let lineCount = text.filter { $0 == "\n" || $0 == "\r\n" }.count
                setMark("[", at: start)
                if cursorAfter {
                    setCursor(buffer.lineStart(min(buffer.lastRow, firstRow + lineCount)))
                } else {
                    setCursor(buffer.firstNonBlank(firstRow))
                }
            case .blockwise:
                let lines = register.blockLines
                // Columns are screen columns, so the block lands under the cursor even past tabs.
                let fromColumn = buffer.displayColumn(of: from)
                let column = fromColumn + (after && !buffer.isEmptyRow(row) ? buffer.displayWidth(at: from, startingAt: fromColumn) : 0)
                var edits: [(range: NSRange, text: String)] = []
                var appended = ""
                for (index, line) in lines.enumerated() {
                    let piece = String(repeating: line, count: times)
                    let target = row + index
                    if target > buffer.lastRow {
                        appended += "\n" + String(repeating: " ", count: column) + piece
                        continue
                    }
                    let spot = buffer.boundary(row: target, displayColumn: column)
                    edits.append((NSRange(location: spot.offset, length: 0), String(repeating: " ", count: spot.shortfall) + piece))
                }
                if !appended.isEmpty {
                    edits.append((NSRange(location: buffer.length, length: 0), appended))
                }
                buffer.replace(edits)
                setCursor(buffer.boundary(row: row, displayColumn: column).offset)
            }
        }
    }

    /// `p` over a visual selection: the selection's text is replaced, and goes to the unnamed
    /// register unless `keepRegister` (`P`).
    func visualPaste(register name: Character?, keepRegister: Bool) {
        guard case .visual(let kind) = mode, let span = visualSpan(linewise: false),
              let register = registers.read(name) else {
            exitVisual()
            return
        }
        let removed = self.register(for: span)
        lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
        mode = .normal
        var text = register.text
        var range = span.range
        if let block = span.block {
            // Replace each row of the block with the text (its rows, for a block register).
            let lines = register.kind == .blockwise ? register.blockLines : [register.text.trimmingCharacters(in: .newlines)]
            buffer.replace(block.enumerated().map { index, row in (range: row, text: lines[min(index, lines.count - 1)]) })
            setCursor(block.first?.location ?? range.location)
        } else {
            if span.rows != nil, register.kind != .linewise {
                text += "\n"
            } else if span.rows == nil, register.kind == .linewise {
                text = "\n" + text
                if text.hasSuffix("\n") { text.removeLast() }
                text += "\n"
                // Splitting the line: the pasted lines go between the two halves.
                range = span.range
            }
            buffer.replace(range, with: text)
            if register.kind == .linewise || span.rows != nil {
                let firstRow = buffer.row(at: range.location) + (span.rows == nil ? 1 : 0)
                setCursor(buffer.firstNonBlank(min(firstRow, buffer.lastRow)))
            } else {
                setCursor(buffer.previousCharacter(before: range.location + (text as NSString).length))
            }
        }
        if !keepRegister {
            registers.storeDelete(removed, into: nil)
        }
    }

    // MARK: - Small edits

    func replaceCharacters(with character: Character, count: Int?) {
        let from = buffer.cursor
        let row = buffer.row(at: from)
        let lineEnd = buffer.lineContentEnd(row)
        var end = from
        for _ in 0..<max(1, count ?? 1) {
            guard end < lineEnd else { return }
            end = buffer.nextCharacter(after: end)
        }
        let range = NSRange(location: from, length: end - from)
        if character == "\n" {
            buffer.replace(range, with: "\n")
            setCursor(buffer.firstNonBlank(min(row + 1, buffer.lastRow)))
        } else {
            let text = String(repeating: String(character), count: max(1, count ?? 1))
            buffer.replace(range, with: text)
            setCursor(buffer.previousCharacter(before: from + (text as NSString).length))
        }
    }

    func visualReplace(with character: Character) {
        guard let span = visualSpan(linewise: false) else { return }
        let ranges: [NSRange]
        if let block = span.block {
            ranges = block
        } else if let rows = span.rows {
            ranges = rows.map { buffer.lineContentRange($0) }
        } else {
            ranges = [span.range]
        }
        let low = min(visualAnchor, visualHead)
        buffer.replace(ranges.map { range in
            let original = buffer.text(in: range)
            let replaced = original.map { $0 == "\n" || $0 == "\r" || $0 == "\r\n" ? String($0) : String(character) }.joined()
            return (range: range, text: replaced)
        })
        exitVisual(cursorAt: span.block?.first?.location ?? (span.rows != nil ? buffer.lineStart(buffer.row(at: low)) : low))
    }

    func toggleCaseCharacters(count: Int?) {
        let from = buffer.cursor
        let lineEnd = buffer.lineContentEnd(buffer.row(at: from))
        guard from < lineEnd else { return }
        var end = from
        for _ in 0..<max(1, count ?? 1) where end < lineEnd {
            end = buffer.nextCharacter(after: end)
        }
        let range = NSRange(location: from, length: end - from)
        let text = transformCase(buffer.text(in: range), .toggleCase)
        buffer.replace(range, with: text)
        setCursor(from + (text as NSString).length)
    }

    /// Joins `lines` rows starting at `fromRow` (`J` joins two). With `spaces`, leading blanks of
    /// each joined line give way to one space, as Vim does.
    func join(fromRow: Int, lines: Int, spaces: Bool) {
        let joins = min(lines - 1, buffer.lastRow - fromRow)
        guard joins > 0 else { return }
        var cursorAt = buffer.cursor
        buffer.performEditGroup {
            for _ in 0..<joins {
                let row = fromRow
                let breakStart = buffer.lineContentEnd(row)
                let next = row + 1
                let nextFirst = buffer.firstNonBlank(next)
                var removeEnd = buffer.lineStart(next)
                var separator = ""
                if spaces {
                    removeEnd = nextFirst
                    let nextEmpty = nextFirst == buffer.lineContentEnd(next)
                    let currentEmpty = breakStart == buffer.lineStart(row)
                    let endsBlank = !currentEmpty && (buffer.unit(at: breakStart - 1).map(IDEVimCharacters.isBlank) ?? false)
                    let startsParen = buffer.unit(at: nextFirst) == 0x29
                    if !nextEmpty, !currentEmpty, !endsBlank, !startsParen { separator = " " }
                }
                buffer.replace(NSRange(location: breakStart, length: removeEnd - breakStart), with: separator)
                cursorAt = breakStart
            }
        }
        setCursor(cursorAt)
    }

    /// ⌃A and ⌃X: adds to the number under or after the cursor on its line (decimal or `0x` hex).
    func increment(by delta: Int) {
        if mode.isVisual, let span = visualSpan(linewise: false) {
            let rows = rows(of: span)
            let first = span.range.location
            exitVisual()
            for row in rows {
                setCursor(row == rows.lowerBound ? first : buffer.lineStart(row))
                incrementOnLine(by: delta)
            }
            setCursor(first)
            return
        }
        incrementOnLine(by: delta)
    }

    private func incrementOnLine(by delta: Int) {
        let from = buffer.cursor
        let row = buffer.row(at: from)
        let start = buffer.lineStart(row)
        let line = buffer.lineText(row)
        guard let regex = try? NSRegularExpression(pattern: "0[xX][0-9A-Fa-f]+|-?[0-9]+") else { return }
        let column = from - start
        let matches = regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
        guard let match = matches.first(where: { NSMaxRange($0.range) > column }) else { return }
        let found = (line as NSString).substring(with: match.range)
        var replacement: String
        if found.lowercased().hasPrefix("0x") {
            let digits = String(found.dropFirst(2))
            guard let value = UInt64(digits, radix: 16) else { return }
            let updated = UInt64(bitPattern: Int64(bitPattern: value) &+ Int64(delta))
            var hex = String(updated, radix: 16, uppercase: digits.contains { $0.isUppercase })
            if hex.count < digits.count { hex = String(repeating: "0", count: digits.count - hex.count) + hex }
            replacement = String(found.prefix(2)) + hex
        } else {
            guard let value = Int(found) else { return }
            let (sum, overflow) = value.addingReportingOverflow(delta)
            replacement = String(overflow ? value : sum)
        }
        let range = NSRange(location: start + match.range.location, length: match.range.length)
        buffer.replace(range, with: replacement)
        setCursor(range.location + (replacement as NSString).length - 1)
    }

    // MARK: - Insert and replace mode

    func beginInsert(_ kind: IDEVimInsertKind, command: IDEVimCommand) {
        let from = buffer.cursor
        let row = buffer.row(at: from)
        buffer.beginUndoStep()
        let at: Int
        switch kind {
        case .before: at = from
        case .after: at = from < buffer.lineContentEnd(row) ? buffer.nextCharacter(after: from) : from
        case .lineStart: at = buffer.firstNonBlank(row)
        case .lineEnd: at = buffer.lineContentEnd(row)
        case .column0: at = buffer.lineStart(row)
        case .lastInsert: at = markOffset("^") ?? from
        case .lineBelow:
            setSelectionsRaw([NSRange(location: buffer.lineContentEnd(row), length: 0)])
            buffer.insertTyped("\n")
            at = buffer.cursor
        case .lineAbove:
            let indent = buffer.indentation(row)
            let start = buffer.lineStart(row)
            buffer.replace(NSRange(location: start, length: 0), with: indent + "\n")
            at = start + (indent as NSString).length
        }
        enterInsert(at: at, command: command, kind: kind, count: max(1, command.count ?? 1), openStep: false)
    }

    func enterInsert(at offset: Int, command: IDEVimCommand?, kind: IDEVimInsertKind?, count: Int, openStep: Bool, multiCaret: Bool = false) {
        if openStep { buffer.beginUndoStep() }
        if !multiCaret { setSelectionsRaw([NSRange(location: offset, length: 0)]) }
        insertSession = InsertSession(start: offset, runs: [NSRange(location: offset, length: 0)], command: command, kind: kind, count: count, multiCaret: multiCaret)
        desiredColumn = nil
        mode = .insert
    }

    /// Escape from insert or replace mode: repeats the insert for a count, remembers it for `.`,
    /// and steps the cursor back onto the last inserted character.
    func exitInsert() {
        let wasReplace = mode == .replace
        guard let session = insertSession else {
            buffer.endUndoStep()
            mode = .normal
            setCursor(buffer.cursor)
            return
        }
        insertSession = nil
        var caret = buffer.cursor
        var inserted: String?
        // The text typed is the run the caret ends in: moving with the arrow keys and typing
        // elsewhere starts a new one, as in Vim, while an edit the editor makes away from the
        // caret (an added import) does not cut the run short.
        if !session.multiCaret,
           let run = session.runs.last(where: { $0.location <= caret && caret <= NSMaxRange($0) }) {
            inserted = buffer.text(in: run)
        }
        if !wasReplace, session.count > 1, let text = inserted, !text.isEmpty {
            var extra = ""
            let lines = session.kind == .lineBelow || session.kind == .lineAbove
            for _ in 1..<min(session.count, Self.maxCount) {
                extra += lines ? "\n" + buffer.indentation(buffer.row(at: caret)) + text : text
            }
            buffer.replace(NSRange(location: caret, length: 0), with: extra)
            caret += (extra as NSString).length
        }
        if let text = inserted, !wasReplace { registers.lastInserted = text }
        buffer.endUndoStep()
        if let command = session.command, !isRepeating, command.isRepeatable {
            lastChange = (command, wasReplace ? nil : inserted)
        }
        setMark("^", at: caret)
        setMark(".", at: max(session.start, caret - 1))
        replaceStack = []
        mode = .normal
        if session.multiCaret {
            setCursor(session.start)
        } else {
            let lineStart = buffer.lineStart(buffer.row(at: caret))
            setCursor(caret > lineStart ? buffer.previousCharacter(before: caret) : caret)
        }
        _ = performHostAction?(.dismissPopups)
    }

    func handleInsertKey(_ key: IDEVimKey) -> Bool {
        if awaitingInsertRegister {
            awaitingInsertRegister = false
            if let name = key.character, let register = registers.read(name) {
                let caret = buffer.cursor
                buffer.replace(NSRange(location: caret, length: 0), with: register.text)
                setSelectionsRaw([NSRange(location: caret + (register.text as NSString).length, length: 0)])
            }
            return true
        }
        if key.isEscape {
            exitInsert()
            return true
        }
        guard key.control else { return false }
        let caret = buffer.cursor
        let row = buffer.row(at: caret)
        let lineStart = buffer.lineStart(row)
        switch key.text {
        case "w":
            guard caret > lineStart else {
                buffer.deleteBackward()
                return true
            }
            let start = max(lineStart, IDEVimMotions.wordBackward(from: caret, big: false, in: buffer) ?? lineStart)
            buffer.replace(NSRange(location: start, length: caret - start), with: "")
            setSelectionsRaw([NSRange(location: start, length: 0)])
        case "u":
            guard caret > lineStart else {
                buffer.deleteBackward()
                return true
            }
            let firstNonBlank = buffer.firstNonBlank(row)
            let start = caret > firstNonBlank ? firstNonBlank : lineStart
            buffer.replace(NSRange(location: start, length: caret - start), with: "")
            setSelectionsRaw([NSRange(location: start, length: 0)])
        case "h":
            buffer.deleteBackward()
        case "r":
            awaitingInsertRegister = true
        case "o":
            exitInsert()
            setCursor(caret)
            oneCommandFromInsert = true
        case "t", "d":
            let before = buffer.length
            shift(rows: row...row, levels: 1, outdent: key.text == "d")
            setSelectionsRaw([NSRange(location: max(buffer.lineStart(row), caret + buffer.length - before), length: 0)])
        default:
            return false
        }
        return true
    }

    func handleReplaceKey(_ key: IDEVimKey) -> Bool {
        if key.isEscape {
            exitInsert()
            return true
        }
        let caret = buffer.cursor
        if key.special == .backspace {
            if let last = replaceStack.popLast() {
                buffer.replace(NSRange(location: last.offset, length: last.insertedLength), with: last.original)
                setSelectionsRaw([NSRange(location: last.offset, length: 0)])
            } else if caret > buffer.lineStart(buffer.row(at: caret)) {
                setSelectionsRaw([NSRange(location: buffer.previousCharacter(before: caret), length: 0)])
            }
            return true
        }
        let typed: String
        if key.special == .enter {
            typed = "\n"
        } else if let character = key.character {
            typed = String(character)
        } else {
            return false
        }
        var replaced = NSRange(location: caret, length: 0)
        if typed != "\n", caret < buffer.lineContentEnd(buffer.row(at: caret)) {
            replaced.length = buffer.nextCharacter(after: caret) - caret
        }
        let original = buffer.text(in: replaced)
        buffer.replace(replaced, with: typed)
        let length = (typed as NSString).length
        replaceStack.append((caret, original, length))
        setSelectionsRaw([NSRange(location: caret + length, length: 0)])
        return true
    }

    /// `I` and `A` in visual mode. In block mode every row gets a caret, so typing goes into
    /// all of them at once.
    func blockInsert(append: Bool, command: IDEVimCommand) {
        guard case .visual(let kind) = mode else { return }
        let low = min(visualAnchor, visualHead)
        let high = max(visualAnchor, visualHead)
        if kind != .block {
            lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
            mode = .normal
            let at: Int
            if kind == .line {
                at = append ? buffer.lineContentEnd(buffer.row(at: high)) : buffer.firstNonBlank(buffer.row(at: low))
            } else {
                at = append ? min(buffer.length, buffer.nextCharacter(after: high)) : low
            }
            enterInsert(at: at, command: nil, kind: nil, count: 1, openStep: true)
            return
        }
        let ranges = blockRanges()
        let (left, right) = blockColumns()
        let firstRow = buffer.row(at: ranges.first?.location ?? low)
        lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
        mode = .normal
        buffer.beginUndoStep()
        var carets: [NSRange] = []
        if append {
            // Rows that stop short of the block's right edge get spaces up to it.
            let edge = right + 1
            var edits: [(range: NSRange, text: String)] = []
            for index in ranges.indices where !blockToLineEnd {
                let row = firstRow + index
                let width = buffer.displayWidth(ofRow: row)
                if width < edge {
                    edits.append((NSRange(location: buffer.lineContentEnd(row), length: 0), String(repeating: " ", count: edge - width)))
                }
            }
            if !edits.isEmpty { buffer.replace(edits) }
            for index in ranges.indices {
                let row = firstRow + index
                let at = blockToLineEnd ? buffer.lineContentEnd(row) : buffer.boundary(row: row, displayColumn: edge).offset
                carets.append(NSRange(location: at, length: 0))
            }
        } else {
            // Rows that end before the block starts are left alone, as in Vim.
            for (index, range) in ranges.enumerated() where buffer.displayWidth(ofRow: firstRow + index) > left {
                carets.append(NSRange(location: range.location, length: 0))
            }
            if carets.isEmpty, let first = ranges.first {
                carets = [NSRange(location: first.location, length: 0)]
            }
        }
        setSelectionsRaw(carets)
        enterInsert(at: carets.first?.location ?? low, command: nil, kind: nil, count: 1, openStep: false, multiCaret: carets.count > 1)
    }
}
