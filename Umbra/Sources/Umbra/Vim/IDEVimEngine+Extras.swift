import Foundation

/// The parts of Vim mode a daily Vim user reaches for beyond the core: vim-surround's `ys`,
/// `ds`, `cs` and visual `S` (as Zed has them), `gn`, `gf`, `:g`, `:m`, `:t` and `:reg`.
extension IDEVimEngine {
    // MARK: - Surround

    /// The text that goes before and after for a surround character. An opening bracket adds a
    /// space inside (`ysiw(` gives `( word )`), a closing one or its letter (`b`, `B`, `r`, `a`)
    /// doesn't; any other character is used on both sides.
    nonisolated static func surroundPair(_ character: Character) -> (open: String, close: String) {
        switch character {
        case "(": return ("( ", " )")
        case ")", "b": return ("(", ")")
        case "{": return ("{ ", " }")
        case "}", "B": return ("{", "}")
        case "[": return ("[ ", " ]")
        case "]", "r": return ("[", "]")
        case "<", ">", "a": return ("<", ">")
        default: return (String(character), String(character))
        }
    }

    /// The bracket pair a surround character stands for, or nil for a quote-like character.
    nonisolated static func surroundBrackets(_ character: Character) -> (open: Character, close: Character)? {
        switch character {
        case "(", ")", "b": return ("(", ")")
        case "{", "}", "B": return ("{", "}")
        case "[", "]", "r": return ("[", "]")
        case "<", ">", "a": return ("<", ">")
        default: return nil
        }
    }

    /// `ys{motion}{char}`: wraps the span. Trailing blanks stay outside (`ysw)` on `foo bar`
    /// gives `(foo) bar`); on whole lines (`yss`) the pair goes around the text after the
    /// indentation.
    func surround(_ span: IDEVimSpan, with character: Character) {
        let pair = Self.surroundPair(character)
        let ranges: [NSRange]
        if let block = span.block {
            ranges = block
        } else if let rows = span.rows {
            ranges = [trimmedTrailingBlanks(NSRange(
                location: buffer.firstNonBlank(rows.lowerBound),
                length: max(0, buffer.lineContentEnd(rows.upperBound) - buffer.firstNonBlank(rows.lowerBound))
            ))]
        } else {
            ranges = [trimmedTrailingBlanks(span.range)]
        }
        var edits: [(range: NSRange, text: String)] = []
        for range in ranges where range.length > 0 {
            edits.append((range: NSRange(location: NSMaxRange(range), length: 0), text: pair.close))
            edits.append((range: NSRange(location: range.location, length: 0), text: pair.open))
        }
        guard !edits.isEmpty else { return }
        buffer.replace(edits)
        setCursor(ranges.first?.location ?? span.range.location)
    }

    private func trimmedTrailingBlanks(_ range: NSRange) -> NSRange {
        var end = NSMaxRange(range)
        while end > range.location, let unit = buffer.unit(at: end - 1),
              IDEVimCharacters.isBlank(unit) || IDEVimCharacters.isLineBreak(unit) {
            end -= 1
        }
        return NSRange(location: range.location, length: end - range.location)
    }

    /// `S{char}` in visual mode. A linewise selection gets the pair on rows of their own, with
    /// the rows between indented one level.
    func visualSurround(_ character: Character) {
        guard case .visual(let kind) = mode, let span = visualSpan(linewise: false) else { return }
        let rows = visualRows()
        lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
        mode = .normal
        guard kind == .line else {
            surround(span, with: character)
            return
        }
        let pair = Self.surroundPair(character)
        let indent = buffer.indentation(rows.lowerBound)
        let open = indent + pair.open.trimmingCharacters(in: .whitespaces)
        let close = indent + pair.close.trimmingCharacters(in: .whitespaces)
        buffer.performEditGroup {
            buffer.replace([
                (range: NSRange(location: buffer.lineContentEnd(rows.upperBound), length: 0), text: "\n" + close),
                (range: NSRange(location: buffer.lineStart(rows.lowerBound), length: 0), text: open + "\n"),
            ])
            shift(rows: (rows.lowerBound + 1)...(rows.upperBound + 1), levels: 1, outdent: false)
        }
        setCursor(buffer.firstNonBlank(rows.lowerBound))
    }

    /// The pair named by `character` around the cursor: its whole extent and what's inside it.
    func surroundingRanges(_ character: Character, count: Int?) -> (outer: NSRange, inner: NSRange)? {
        let at = cursor
        if let brackets = Self.surroundBrackets(character) {
            guard let outer = IDEVimTextObjects.pair(
                open: brackets.open, close: brackets.close, at: at, inner: false, count: max(1, count ?? 1), in: buffer
            )?.range, outer.length >= 2 else { return nil }
            return (outer, NSRange(location: outer.location + 1, length: outer.length - 2))
        }
        if character == "t" {
            guard let outer = IDEVimTextObjects.tag(at: at, inner: false, count: max(1, count ?? 1), in: buffer)?.range,
                  let inner = IDEVimTextObjects.tag(at: at, inner: true, count: max(1, count ?? 1), in: buffer)?.range else {
                return nil
            }
            return (outer, inner)
        }
        guard let inner = IDEVimTextObjects.quote(character, at: at, inner: true, in: buffer)?.range,
              inner.location > 0 else { return nil }
        return (NSRange(location: inner.location - 1, length: inner.length + 2), inner)
    }

    /// `ds{char}`. `ds(` (the opening bracket) also removes the blanks just inside.
    func deleteSurround(_ character: Character, count: Int?) {
        guard let found = surroundingRanges(character, count: count) else { return }
        var text = buffer.text(in: found.inner)
        if "({[".contains(character) { text = text.trimmingCharacters(in: .whitespaces) }
        buffer.replace(found.outer, with: text)
        setCursor(found.outer.location)
    }

    /// `cs{old}{new}`: `cs"'` turns `"hi"` into `'hi'`; `cs)[` adds spaces inside, `cs(]`
    /// drops them.
    func changeSurround(_ old: Character, to new: Character, count: Int?) {
        guard let found = surroundingRanges(old, count: count) else { return }
        var text = buffer.text(in: found.inner)
        if "({[".contains(old) { text = text.trimmingCharacters(in: .whitespaces) }
        let pair = Self.surroundPair(new)
        buffer.replace(found.outer, with: pair.open + text + pair.close)
        setCursor(found.outer.location)
    }

    // MARK: - gn

    /// The match of the last search that the cursor is on, else the next one (`gn`) or the
    /// previous one (`gN`), wrapping around the document. `extending` (in visual mode) skips
    /// the match under the cursor.
    func searchMatch(forward: Bool, from: Int, extending: Bool) -> NSRange? {
        guard let search = lastSearch, !search.pattern.isEmpty else {
            message = "No previous regular expression"
            return nil
        }
        let converted = IDEVimRegex.pattern(from: search.pattern)
        let sensitive = converted.caseSensitive ?? searchIsCaseSensitive(search.pattern)
        func find(_ offset: Int, _ forward: Bool) -> NSRange? {
            buffer.find(pattern: converted.icu, caseSensitive: sensitive, startGroup: converted.startGroup, from: offset, forward: forward)
        }
        if !extending, let under = find(from + 1, false), under.location <= from, from < NSMaxRange(under) {
            return under
        }
        if let next = find(from, forward) { return next }
        let wrapped = find(forward ? -1 : buffer.length + 1, forward)
        if wrapped == nil { message = "Pattern not found: \(search.pattern)" }
        return wrapped
    }

    /// `gn` / `gN`: selects the match; in visual mode the selection grows to the next one.
    func selectSearchMatch(forward: Bool) {
        if mode.isVisual {
            guard let match = searchMatch(forward: forward, from: visualHead, extending: true), match.length > 0 else { return }
            if mode != .visual(.character) { mode = .visual(.character) }
            visualHead = forward ? buffer.previousCharacter(before: NSMaxRange(match)) : match.location
            applyVisualSelection()
            return
        }
        guard let match = searchMatch(forward: forward, from: cursor, extending: false), match.length > 0 else { return }
        enterVisual(.character)
        let last = buffer.previousCharacter(before: NSMaxRange(match))
        visualAnchor = forward ? match.location : last
        visualHead = forward ? last : match.location
        applyVisualSelection()
    }

    // MARK: - gf

    /// The file name under the cursor and any `:line:column` after it.
    func fileNameUnderCursor() -> (path: String, row: Int?, column: Int?)? {
        let row = currentRow
        let line = buffer.lineText(row) as NSString
        let column = min(cursor - buffer.lineStart(row), max(0, line.length - 1))
        guard line.length > 0 else { return nil }
        func isNameCharacter(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            if CharacterSet.alphanumerics.contains(scalar) { return true }
            return "/._-~+@$%#=,:".unicodeScalars.contains(scalar)
        }
        var start = column
        var end = column
        guard isNameCharacter(line.character(at: column)) else { return nil }
        while start > 0, isNameCharacter(line.character(at: start - 1)) { start -= 1 }
        while end < line.length, isNameCharacter(line.character(at: end)) { end += 1 }
        var name = line.substring(with: NSRange(location: start, length: end - start))
        while let last = name.last, ".,:".contains(last) { name.removeLast() }
        // `path:12` or `path:12:5` (compiler output, stack traces).
        var parts = name.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        var lineNumber: Int?
        var columnNumber: Int?
        if parts.count >= 3, let a = Int(parts[parts.count - 2]), let b = Int(parts[parts.count - 1]) {
            lineNumber = a
            columnNumber = b
            parts.removeLast(2)
        } else if parts.count >= 2, let a = Int(parts[parts.count - 1]) {
            lineNumber = a
            parts.removeLast()
        }
        let path = parts.joined(separator: ":")
        guard !path.isEmpty else { return nil }
        return (path, lineNumber.map { max(0, $0 - 1) }, columnNumber.map { max(0, $0 - 1) })
    }

    /// `gf`: opens the file named under the cursor, looked up from the current file's folder,
    /// then the project's folder. A `:line` after the name goes to that line.
    func goToFile() {
        if mode.isVisual { exitVisual() }
        guard let found = fileNameUnderCursor() else {
            message = "No file name under cursor"
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if found.path.hasPrefix("/") {
            candidates = [found.path]
        } else if found.path == "~" || found.path.hasPrefix("~/") {
            candidates = [home + found.path.dropFirst()]
        } else {
            if let current = buffer.documentPath {
                candidates.append(((current as NSString).deletingLastPathComponent as NSString).appendingPathComponent(found.path))
            }
            if let root = hostQuery?(.projectRoot) {
                candidates.append((root as NSString).appendingPathComponent(found.path))
            }
        }
        guard let path = candidates.map({ ($0 as NSString).standardizingPath }).first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            message = "Can't find file \"\(found.path)\""
            return
        }
        setMark("'", at: cursor)
        if performHostAction?(.openFile(path: path, row: found.row, column: found.column, split: nil)) != true {
            message = "Not available here"
        }
        lastSetSelections = []
        syncFromBuffer()
    }

    // MARK: - :g

    /// `globalRows` after one change: starts at or after an insertion move with it; a start
    /// inside replaced text is dropped (its row is gone).
    nonisolated static func movedGlobalRows(_ rows: [Int], after change: IDEVimTextChange) -> [Int] {
        let range = change.range
        return rows.compactMap { start -> Int? in
            if range.length == 0 {
                return start >= range.location ? start + change.delta : start
            }
            if start >= NSMaxRange(range) { return start + change.delta }
            if start >= range.location { return nil }
            return start
        }
    }

    /// `:g/pattern/command` runs the ex command on every row in `rows` that matches (`:g!` and
    /// `:v` on every row that doesn't), with the cursor on that row. Rows are marked first, so
    /// `:g/^/m0` reverses the file. Without a command the matching rows are counted.
    func global(rows: ClosedRange<Int>, arguments: String, invert: Bool) {
        guard globalRows == nil else {
            message = "Cannot do :global recursive"
            return
        }
        var rest = Substring(arguments)
        guard let delimiter = rest.first, !delimiter.isLetter, !delimiter.isNumber, delimiter != " ",
              delimiter != "\\", delimiter != "\"", delimiter != "|" else {
            message = "Regular expression missing from :global"
            return
        }
        rest = rest.dropFirst()
        var pattern = ""
        while let character = rest.first {
            rest = rest.dropFirst()
            if character == "\\", let next = rest.first {
                rest = rest.dropFirst()
                if next != delimiter { pattern.append(character) }
                pattern.append(next)
                continue
            }
            if character == delimiter { break }
            pattern.append(character)
        }
        let command = String(rest).trimmingCharacters(in: .whitespaces)
        if pattern.isEmpty {
            guard let last = lastSearch?.pattern, !last.isEmpty else {
                message = "No previous regular expression"
                return
            }
            pattern = last
        } else {
            lastSearch = (pattern, true)
            registers.lastSearch = pattern
        }
        let converted = IDEVimRegex.pattern(from: pattern)
        let sensitive = converted.caseSensitive ?? searchIsCaseSensitive(pattern)
        guard let regex = try? NSRegularExpression(pattern: converted.icu, options: converted.options(caseSensitive: sensitive)) else {
            message = "Invalid pattern: \(pattern)"
            return
        }
        var starts: [Int] = []
        for row in rows {
            let text = buffer.lineText(row)
            let found = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
            if found != invert { starts.append(buffer.lineStart(row)) }
        }
        guard !starts.isEmpty else {
            message = "Pattern not found: \(pattern)"
            return
        }
        guard !command.isEmpty, command != "p", command != "print" else {
            message = "\(starts.count) matching line\(starts.count == 1 ? "" : "s")"
            setCursor(buffer.firstNonBlank(buffer.row(at: starts[starts.count - 1])))
            return
        }
        let linesBefore = buffer.lineCount
        globalRows = starts
        defer { globalRows = nil }
        buffer.performEditGroup {
            while let start = globalRows?.first {
                globalRows?.removeFirst()
                let row = buffer.row(at: min(start, buffer.length))
                if mode.isVisual { exitVisual() }
                setCursor(buffer.lineStart(row))
                runEx(command)
            }
        }
        let change = buffer.lineCount - linesBefore
        if change < -2 { message = "\(-change) fewer lines" } else if change > 2 { message = "\(change) more lines" }
    }

    // MARK: - :m and :t

    /// The row that `:m` / `:t` put the lines after: -1 for `0` (above the first row).
    private func destinationRow(_ argument: String) -> Int? {
        let text = argument.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty, text.allSatisfy({ $0 == "0" }) { return -1 }
        if let sign = text.first, sign == "+" || sign == "-" {
            let digits = text.dropFirst()
            guard digits.allSatisfy(\.isNumber) else { return nil }
            let amount = digits.isEmpty ? 1 : (Int(digits) ?? 0)
            return min(buffer.lastRow, max(-1, currentRow + (sign == "+" ? amount : -amount)))
        }
        var rest = Substring(text)
        guard case .success(let range?) = parseRange(&rest), rest.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return min(buffer.lastRow, range.upperBound)
    }

    /// Where to insert `rows` so they land after `destination`, and the text to insert there.
    private func insertion(of text: String, after destination: Int) -> (NSRange, String) {
        if destination < 0 {
            return (NSRange(location: 0, length: 0), text + "\n")
        }
        if destination < buffer.lastRow {
            return (NSRange(location: buffer.lineStart(destination + 1), length: 0), text + "\n")
        }
        return (NSRange(location: buffer.lineContentEnd(buffer.lastRow), length: 0), "\n" + text)
    }

    private func rowsText(_ rows: ClosedRange<Int>) -> String {
        let start = buffer.lineStart(rows.lowerBound)
        return buffer.text(in: NSRange(location: start, length: buffer.lineContentEnd(rows.upperBound) - start))
    }

    /// `:m {address}`: moves the rows below the address (`:m0` to the top, `:m+1` down one,
    /// `:m-2` up one). The cursor ends on the last moved row.
    func moveRows(_ rows: ClosedRange<Int>, to argument: String) {
        guard let destination = destinationRow(argument) else {
            message = "Invalid address"
            return
        }
        if destination >= rows.lowerBound, destination < rows.upperBound {
            message = "Cannot move a range of lines into itself"
            return
        }
        let finalRow = destination < rows.lowerBound ? destination + rows.count : destination
        guard destination != rows.lowerBound - 1, destination != rows.upperBound else {
            setCursor(buffer.firstNonBlank(rows.upperBound))
            return
        }
        let text = rowsText(rows)
        let removal: NSRange
        if rows.upperBound < buffer.lastRow {
            removal = NSRange(location: buffer.lineStart(rows.lowerBound), length: buffer.lineStart(rows.upperBound + 1) - buffer.lineStart(rows.lowerBound))
        } else {
            let start = buffer.lineContentEnd(rows.lowerBound - 1)
            removal = NSRange(location: start, length: buffer.lineContentEnd(rows.upperBound) - start)
        }
        let (place, inserted) = insertion(of: text, after: destination)
        // The later edit first, so the earlier one's offsets still hold (they may touch).
        buffer.performEditGroup {
            if place.location >= NSMaxRange(removal) {
                buffer.replace(place, with: inserted)
                buffer.replace(removal, with: "")
            } else {
                buffer.replace(removal, with: "")
                buffer.replace(place, with: inserted)
            }
        }
        setCursor(buffer.firstNonBlank(min(buffer.lastRow, finalRow)))
    }

    /// `:t {address}` / `:co {address}`: copies the rows below the address.
    func copyRows(_ rows: ClosedRange<Int>, to argument: String) {
        guard let destination = destinationRow(argument) else {
            message = "Invalid address"
            return
        }
        let (place, inserted) = insertion(of: rowsText(rows), after: destination)
        buffer.replace(place, with: inserted)
        setCursor(buffer.firstNonBlank(min(buffer.lastRow, destination + rows.count)))
    }

    // MARK: - :reg

    /// `:reg` (or `:reg aq`): each register that holds text, as one line for the status bar.
    func registersListing(_ names: String) -> String {
        let wanted = Set(names.filter { !$0.isWhitespace })
        var order: [Character] = ["\""]
        order += Array("0123456789abcdefghijklmnopqrstuvwxyz-.:/")
        if wanted.contains("+") { order.append("+") }
        if wanted.contains("*") { order.append("*") }
        var entries: [String] = []
        for name in order where wanted.isEmpty || wanted.contains(name) {
            guard let register = registers.read(name), !register.text.isEmpty else { continue }
            var shown = register.text
                .replacingOccurrences(of: "\r\n", with: "^J")
                .replacingOccurrences(of: "\n", with: "^J")
                .replacingOccurrences(of: "\t", with: "^I")
            if shown.count > 40 { shown = String(shown.prefix(40)) + "…" }
            entries.append("\"\(name) \(shown)")
        }
        return entries.isEmpty ? "No registers set" : entries.joined(separator: "  ")
    }
}
