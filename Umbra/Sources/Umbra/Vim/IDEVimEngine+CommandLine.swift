import Foundation

/// The command line (`:`, `/`, `?`) and the ex commands Umbra's Vim mode knows: `:w`, `:q`,
/// `:wq`, `:x`, `:wa`, `:qa`, `:<line>`, `:s`, `:&`, `:noh`, `:d`, `:y`, `:>`, `:<`, `:j`,
/// `:norm`, `:sort` and `:set ic`.
extension IDEVimEngine {
    func openCommandLine(_ prefix: Character, text: String = "", pending: IDEVimCommand?) {
        commandLine = IDEVimCommandLine(prefix: prefix, text: text, pending: pending)
        historyIndex = nil
        awaitingCommandLineRegister = false
    }

    func handleCommandLineKey(_ key: IDEVimKey) {
        guard var line = commandLine else { return }
        if awaitingCommandLineRegister {
            awaitingCommandLineRegister = false
            if let name = key.character, let register = registers.read(name) {
                line.text += register.text.components(separatedBy: .newlines).first ?? ""
            }
            commandLine = line
            return
        }
        if key.isEscape {
            commandLine = nil
            return
        }
        if key.special == .enter {
            commandLine = nil
            run(line)
            return
        }
        if key.special == .backspace || (key.control && key.text == "h") {
            if line.text.isEmpty {
                commandLine = nil
                return
            }
            line.text.removeLast()
            commandLine = line
            return
        }
        if key.special == .up || key.special == .down {
            let history = line.prefix == ":" ? commandHistory : searchHistory
            guard !history.isEmpty else { return }
            var index = historyIndex ?? history.count
            index = min(max(0, index + (key.special == .up ? -1 : 1)), history.count)
            historyIndex = index
            line.text = index < history.count ? history[index] : ""
            commandLine = line
            return
        }
        if key.control {
            switch key.text {
            case "u":
                line.text = ""
            case "w":
                while line.text.last == " " { line.text.removeLast() }
                while let last = line.text.last, last != " " { line.text.removeLast() }
            case "r":
                awaitingCommandLineRegister = true
            default:
                break
            }
            commandLine = line
            return
        }
        if key.special == .tab {
            line.text += "\t"
        } else if key.special == nil {
            line.text += key.text
        }
        commandLine = line
    }

    private func run(_ line: IDEVimCommandLine) {
        if line.prefix == ":" {
            if !line.text.isEmpty {
                commandHistory.append(line.text)
                registers.lastCommandLine = line.text
            }
            runEx(line.text)
            return
        }
        let forward = line.prefix == "/"
        let pattern: String
        if line.text.isEmpty {
            guard let last = lastSearch else {
                message = "No previous regular expression"
                return
            }
            pattern = last.pattern
        } else {
            pattern = line.text
            searchHistory.append(pattern)
        }
        lastSearch = (pattern, forward)
        registers.lastSearch = pattern
        if let pending = line.pending, case .operatorSearch(let op, _) = pending.action {
            var command = pending
            command.action = .operate(op, .motion(.searchNext(reversed: false)))
            operate(op, .motion(.searchNext(reversed: false)), command: command)
        } else {
            move(.searchNext(reversed: false), count: line.pending?.count)
        }
    }

    // MARK: - Ex commands

    func runEx(_ input: String) {
        var text = Substring(input.trimmingCharacters(in: .whitespaces))
        while text.first == ":" { text = text.dropFirst() }
        text = text.drop(while: { $0 == " " })
        guard !text.isEmpty else { return }

        let range: ClosedRange<Int>?
        switch parseRange(&text) {
        case .failure:
            message = "Invalid range"
            return
        case .success(let parsed):
            range = parsed
        }
        text = text.drop(while: { $0 == " " })

        // The command's name: letters, or a run of one symbol (`>>`, `&&`).
        var name = ""
        if let first = text.first, first.isLetter {
            name = String(text.prefix(while: { $0.isLetter }))
        } else if let first = text.first, "&<>".contains(first) {
            name = String(text.prefix(while: { $0 == first }))
        }
        text = text.dropFirst(name.count)
        var bang = false
        if text.first == "!" {
            bang = true
            text = text.dropFirst()
        }
        let arguments = String(text).trimmingCharacters(in: .whitespaces)
        let current = currentRow...currentRow
        let rows = range.map { clampRows($0) } ?? current

        if name.isEmpty {
            guard let range else {
                message = "Not an editor command: \(input)"
                return
            }
            if mode.isVisual { exitVisual() }
            setMark("'", at: cursor)
            setCursor(buffer.firstNonBlank(min(range.upperBound, buffer.lastRow)))
            return
        }

        func matches(_ full: String, _ minimum: Int) -> Bool {
            name.count >= minimum && full.hasPrefix(name)
        }

        if matches("write", 1) {
            run(.save)
        } else if matches("wall", 2) {
            run(.saveAll)
        } else if matches("wqall", 3) || matches("xall", 2) {
            run(.saveAll)
            run(.closeAll(force: false))
        } else if matches("wq", 2) || matches("xit", 1) || matches("exit", 3) {
            run(.saveAndClose)
        } else if matches("qall", 2) || matches("quitall", 5) {
            run(.closeAll(force: bang))
        } else if matches("quit", 1) {
            run(.close(force: bang))
        } else if matches("substitute", 1) {
            substitute(rows: rows, arguments: arguments)
        } else if name == "&" || name == "&&" {
            repeatSubstitute(onRows: rows, keepFlags: name == "&&")
        } else if matches("nohlsearch", 3) {
            message = nil
        } else if matches("delete", 1) {
            let span = linesSpan(rows)
            registers.storeDelete(register(for: span), into: registerName(arguments))
            delete(span)
        } else if matches("yank", 1) {
            registers.storeYank(register(for: linesSpan(rows)), into: registerName(arguments))
        } else if name.first == ">" || name.first == "<" {
            shift(rows: rows, levels: name.count, outdent: name.first == "<")
            setCursor(buffer.firstNonBlank(rows.upperBound))
        } else if matches("join", 1) {
            join(fromRow: rows.lowerBound, lines: max(2, rows.count), spaces: !bang)
        } else if matches("normal", 4) {
            runNormal(rows: rows, keys: arguments)
        } else if matches("sort", 3) {
            sortRows(range.map { clampRows($0) } ?? 0...buffer.lastRow, reverse: bang, flags: arguments)
        } else if matches("set", 2) {
            set(arguments)
        } else {
            message = "Not an editor command: \(input.trimmingCharacters(in: .whitespaces))"
        }
    }

    private func run(_ action: IDEVimHostAction) {
        if performHostAction?(action) != true {
            message = "Not available here"
        }
    }

    private func registerName(_ arguments: String) -> Character? {
        guard let first = arguments.first, IDEVimRegisters.isValidName(first), !first.isNumber else { return nil }
        return first
    }

    private func clampRows(_ rows: ClosedRange<Int>) -> ClosedRange<Int> {
        let low = min(max(0, rows.lowerBound), buffer.lastRow)
        let high = min(max(0, rows.upperBound), buffer.lastRow)
        return min(low, high)...max(low, high)
    }

    enum RangeError: Error { case invalid }

    /// `%`, `.`, `$`, a line number, `'x` (a mark), each with `+n`/`-n`, and `a,b` or `a;b`.
    func parseRange(_ text: inout Substring) -> Result<ClosedRange<Int>?, RangeError> {
        if text.first == "%" {
            text = text.dropFirst()
            return .success(0...buffer.lastRow)
        }
        guard let first = parseAddress(&text) else { return .success(nil) }
        guard let start = first else { return .failure(.invalid) }
        if text.first == "," || text.first == ";" {
            text = text.dropFirst()
            guard let second = parseAddress(&text), let end = second else { return .failure(.invalid) }
            return .success(min(start, end)...max(start, end))
        }
        return .success(start...start)
    }

    /// nil when there is no address; `.some(nil)` when there is one that can't be used.
    private func parseAddress(_ text: inout Substring) -> Int?? {
        var row: Int?
        var found = false
        if let first = text.first {
            if first == "." {
                row = currentRow
                text = text.dropFirst()
                found = true
            } else if first == "$" {
                row = buffer.lastRow
                text = text.dropFirst()
                found = true
            } else if first.isNumber {
                let digits = text.prefix(while: { $0.isNumber })
                text = text.dropFirst(digits.count)
                row = (Int(digits) ?? 1) - 1
                found = true
            } else if first == "'" {
                text = text.dropFirst()
                guard let mark = text.first else { return .some(nil) }
                text = text.dropFirst()
                guard let offset = markOffset(mark) else { return .some(nil) }
                row = buffer.row(at: offset)
                found = true
            }
        }
        while let sign = text.first, sign == "+" || sign == "-" {
            text = text.dropFirst()
            let digits = text.prefix(while: { $0.isNumber })
            text = text.dropFirst(digits.count)
            let amount = digits.isEmpty ? 1 : (Int(digits) ?? 0)
            row = (row ?? currentRow) + (sign == "+" ? amount : -amount)
            found = true
        }
        guard found else { return nil }
        return .some(row.map { max(0, $0) })
    }

    // MARK: - Substitute

    func substitute(rows: ClosedRange<Int>, arguments: String) {
        var rest = Substring(arguments)
        let pattern: String
        let replacement: String
        let flags: String
        if let delimiter = rest.first, !delimiter.isLetter, !delimiter.isNumber, delimiter != " ", delimiter != "\"", delimiter != "|", delimiter != "&" {
            rest = rest.dropFirst()
            func part() -> String {
                var out = ""
                while let character = rest.first {
                    rest = rest.dropFirst()
                    if character == "\\", let next = rest.first {
                        rest = rest.dropFirst()
                        if next != delimiter { out.append(character) }
                        out.append(next)
                        continue
                    }
                    if character == delimiter { return out }
                    out.append(character)
                }
                return out
            }
            let typedPattern = part()
            replacement = part()
            flags = String(rest).trimmingCharacters(in: .whitespaces)
            if typedPattern.isEmpty {
                guard let last = lastSubstitute?.pattern ?? lastSearch?.pattern else {
                    message = "No previous regular expression"
                    return
                }
                pattern = last
            } else {
                pattern = typedPattern
            }
        } else {
            // `:s` alone (or with new flags) repeats the last substitute.
            guard let last = lastSubstitute else {
                message = "No previous substitute regular expression"
                return
            }
            pattern = last.pattern
            replacement = last.replacement
            flags = String(rest).replacingOccurrences(of: "&", with: last.flags).trimmingCharacters(in: .whitespaces)
        }
        lastSubstitute = (pattern, replacement, flags)
        lastSearch = (pattern, true)
        registers.lastSearch = pattern
        performSubstitute(rows: rows, pattern: pattern, replacement: replacement, flags: flags)
    }

    func repeatSubstitute(onRows rows: ClosedRange<Int>, keepFlags: Bool) {
        guard let last = lastSubstitute else {
            message = "No previous substitute regular expression"
            return
        }
        performSubstitute(rows: rows, pattern: last.pattern, replacement: last.replacement, flags: keepFlags ? last.flags : "")
    }

    /// Replaces matches line by line, so a pattern can't span lines.
    func performSubstitute(rows: ClosedRange<Int>, pattern: String, replacement: String, flags: String) {
        let converted = IDEVimRegex.pattern(from: pattern)
        var caseSensitive = converted.caseSensitive ?? defaultCaseSensitive
        if flags.contains("i") { caseSensitive = false }
        if flags.contains("I") { caseSensitive = true }
        let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        guard let regex = try? NSRegularExpression(pattern: converted.icu, options: options) else {
            message = "Invalid pattern: \(pattern)"
            return
        }
        let template = IDEVimRegex.template(from: replacement)
        let global = flags.contains("g")
        var edits: [(range: NSRange, text: String)] = []
        var changedRows: [Int] = []
        for row in rows where row <= buffer.lastRow {
            let lineRange = buffer.lineContentRange(row)
            let line = buffer.text(in: lineRange)
            let found = regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            let used = global ? found : Array(found.prefix(1))
            guard !used.isEmpty else { continue }
            for match in used {
                let text = regex.replacementString(for: match, in: line, offset: 0, template: template)
                edits.append((NSRange(location: lineRange.location + match.range.location, length: match.range.length), text))
            }
            changedRows.append(row)
        }
        guard !edits.isEmpty else {
            message = "Pattern not found: \(pattern)"
            return
        }
        if flags.contains("n") {
            message = "\(edits.count) matches on \(changedRows.count) lines"
            return
        }
        if mode.isVisual { exitVisual() }
        buffer.replace(edits)
        if let last = changedRows.last {
            setMark("'", at: cursor)
            setCursor(buffer.firstNonBlank(min(last, buffer.lastRow)))
        }
        if edits.count > 1 {
            message = "\(edits.count) substitutions on \(changedRows.count) lines"
        }
    }

    // MARK: - Other ex commands

    /// `:normal keys` on each row: the keys run from the row's start, then any insert ends.
    func runNormal(rows: ClosedRange<Int>, keys: String) {
        let parsed = IDEVimKey.parse(keys)
        guard !parsed.isEmpty else { return }
        buffer.performEditGroup {
            var row = rows.lowerBound
            var remaining = rows.count
            while remaining > 0, row <= buffer.lastRow {
                let linesBefore = buffer.lineCount
                if mode.isVisual { exitVisual() }
                mode = .normal
                setCursor(buffer.lineStart(row))
                replayDepth += 1
                for key in parsed { handleOrType(key) }
                replayDepth -= 1
                if mode == .insert || mode == .replace { exitInsert() }
                if mode.isVisual { exitVisual() }
                pendingKeys = []
                commandLine = nil
                row += 1 + (buffer.lineCount - linesBefore)
                remaining -= 1
            }
        }
    }

    func sortRows(_ rows: ClosedRange<Int>, reverse: Bool, flags: String) {
        var lines = rows.map { buffer.lineText($0) }
        if flags.contains("n") {
            func number(_ line: String) -> Int {
                let digits = line.drop(while: { !$0.isNumber && $0 != "-" }).prefix(while: { $0.isNumber || $0 == "-" })
                return Int(digits) ?? Int.min
            }
            lines.sort { number($0) < number($1) }
        } else if flags.contains("i") {
            lines.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        } else {
            lines.sort()
        }
        if reverse { lines.reverse() }
        if flags.contains("u") {
            var unique: [String] = []
            for line in lines where unique.last.map({ flags.contains("i") ? $0.lowercased() != line.lowercased() : $0 != line }) ?? true {
                unique.append(line)
            }
            lines = unique
        }
        let start = buffer.lineStart(rows.lowerBound)
        buffer.replace(NSRange(location: start, length: buffer.lineContentEnd(rows.upperBound) - start), with: lines.joined(separator: "\n"))
        setCursor(buffer.firstNonBlank(rows.lowerBound))
    }

    private func set(_ arguments: String) {
        for option in arguments.split(separator: " ") {
            switch option {
            case "ic", "ignorecase": defaultCaseSensitive = false
            case "noic", "noignorecase": defaultCaseSensitive = true
            default: message = "Unknown option: \(option)"
            }
        }
    }
}
