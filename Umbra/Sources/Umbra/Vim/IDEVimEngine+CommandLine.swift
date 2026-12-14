import Foundation

/// The command line (`:`, `/`, `?`) and the ex commands Umbra's Vim mode knows: `:w`, `:q`,
/// `:wq`, `:x`, `:wa`, `:qa`, `:<line>`, `:s`, `:&`, `:noh`, `:d`, `:y`, `:>`, `:<`, `:j`,
/// `:norm`, `:sort`, `:set`, `:e`, `:enew`, `:sp`, `:vs`, `:new`, `:vnew`, `:bn`, `:bp`,
/// `:bf`, `:bl`, `:b`, `:ls`, `:only`, `:close`, `:marks`, `:delm`, and the `:map` family.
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
            runNormal(rows: rows, keys: arguments, noremap: bang)
        } else if matches("sort", 3) {
            sortRows(range.map { clampRows($0) } ?? 0...buffer.lastRow, reverse: bang, flags: arguments)
        } else if matches("edit", 1) {
            edit(arguments, force: bang, split: nil)
        } else if matches("enew", 3) {
            run(.newFile(split: nil))
        } else if matches("split", 2) {
            arguments.isEmpty ? run(.split(.below)) : edit(arguments, force: bang, split: .below)
        } else if matches("vsplit", 2) {
            arguments.isEmpty ? run(.split(.right)) : edit(arguments, force: bang, split: .right)
        } else if name == "new" {
            arguments.isEmpty ? run(.newFile(split: .below)) : edit(arguments, force: bang, split: .below)
        } else if matches("vnew", 3) {
            arguments.isEmpty ? run(.newFile(split: .right)) : edit(arguments, force: bang, split: .right)
        } else if matches("bnext", 2) || matches("tabnext", 4) {
            for _ in 0..<(range.map { $0.upperBound + 1 } ?? 1) { run(.selectTab(.next)) }
        } else if matches("bprevious", 2) || matches("bNext", 2) || matches("tabprevious", 4) || matches("tabNext", 4) {
            for _ in 0..<(range.map { $0.upperBound + 1 } ?? 1) { run(.selectTab(.previous)) }
        } else if matches("bfirst", 2) || matches("brewind", 2) || matches("tabfirst", 4) || matches("tabrewind", 4) {
            run(.selectTab(.first))
        } else if matches("blast", 2) || matches("tablast", 4) {
            run(.selectTab(.last))
        } else if matches("buffer", 1) {
            buffer(arguments, count: range.map { $0.upperBound + 1 })
        } else if name == "ls" || matches("buffers", 7) || matches("files", 5) {
            message = hostQuery?(.tabList) ?? "Not available here"
        } else if matches("only", 2) {
            run(.onlyPane)
        } else if matches("close", 3) {
            run(.closePane)
        } else if matches("global", 1) {
            global(rows: range.map { clampRows($0) } ?? 0...buffer.lastRow, arguments: arguments, invert: bang)
        } else if matches("vglobal", 1) {
            global(rows: range.map { clampRows($0) } ?? 0...buffer.lastRow, arguments: arguments, invert: true)
        } else if matches("move", 1) {
            moveRows(rows, to: arguments)
        } else if name == "t" || matches("copy", 2) {
            copyRows(rows, to: arguments)
        } else if matches("registers", 3) || matches("display", 2) {
            message = registersListing(arguments)
        } else if matches("marks", 4) {
            message = marksListing(arguments)
        } else if matches("delmarks", 4) {
            deleteMarks(arguments, all: bang)
        } else if runMapCommand(name, bang: bang, arguments: arguments) {
            // `:map`, `:nnoremap`, `:unmap`, `:let mapleader`, `:source`
        } else {
            message = "Not an editor command: \(input.trimmingCharacters(in: .whitespaces))"
        }
    }

    // MARK: - Files, splits and tabs

    /// `:e file`, `:sp file`, `:vs file`; `:e` alone and `:e!` read the file again.
    private func edit(_ argument: String, force: Bool, split: IDEVimSplit?) {
        guard !argument.isEmpty else {
            run(.reloadFile(force: force))
            return
        }
        guard let path = Self.expandPath(
            argument, currentFile: buffer.documentPath, projectRoot: hostQuery?(.projectRoot),
            home: FileManager.default.homeDirectoryForCurrentUser.path
        ) else {
            message = "No file name to expand % in"
            return
        }
        if path == buffer.documentPath, split == nil {
            run(.reloadFile(force: force))
            return
        }
        run(.openFile(path: path, row: nil, column: nil, split: split))
    }

    /// `:b 3` (or `:3b`) goes to the third tab, `:b name` to the first whose name has `name` in it.
    private func buffer(_ argument: String, count: Int?) {
        if let number = Int(argument) ?? (argument.isEmpty ? count : nil) {
            run(.selectTab(.number(number)))
        } else if !argument.isEmpty {
            run(.selectTab(.named(argument)))
        }
    }

    /// The path `:e` opens for `argument`: `%` is the current file (`%:h` its folder, `%:t` its
    /// name, `%:p` the same as `%`), `~` the home folder, and a relative path is taken from the
    /// project's folder, or the current file's when there is no project. Nil when `%` names no
    /// file.
    static func expandPath(_ argument: String, currentFile: String?, projectRoot: String?, home: String) -> String? {
        var text = argument.replacingOccurrences(of: "\\ ", with: " ")
        if text.hasPrefix("%") {
            guard let currentFile else { return nil }
            var rest = text.dropFirst()
            var path = currentFile
            while rest.hasPrefix(":") {
                let modifier = rest.dropFirst().first
                switch modifier {
                case "p": break
                case "h": path = (path as NSString).deletingLastPathComponent
                case "t": path = (path as NSString).lastPathComponent
                case "r": path = (path as NSString).deletingPathExtension
                case "e": path = (path as NSString).pathExtension
                default: return nil
                }
                rest = rest.dropFirst(2)
            }
            text = path + rest
        }
        if text == "~" || text.hasPrefix("~/") {
            text = home + text.dropFirst()
        }
        if !text.hasPrefix("/") {
            let base = projectRoot ?? currentFile.map { ($0 as NSString).deletingLastPathComponent }
            guard let base else { return nil }
            text = (base as NSString).appendingPathComponent(text)
        }
        return (text as NSString).standardizingPath
    }

    // MARK: - Marks

    /// `:marks` (or `:marks aB`): the marks with their line, as one line for the status bar.
    private func marksListing(_ names: String) -> String {
        var entries: [String] = []
        let wanted = Set(names.filter { !$0.isWhitespace })
        for (name, position) in marks.sorted(by: { $0.key < $1.key }) where wanted.isEmpty || wanted.contains(name) {
            entries.append("\(name) \(position.row + 1):\(position.column)")
        }
        for name in "ABCDEFGHIJKLMNOPQRSTUVWXYZ" where wanted.isEmpty || wanted.contains(name) {
            guard let mark = fileMarks.mark(name) else { continue }
            entries.append("\(name) \((mark.path as NSString).lastPathComponent):\(mark.row + 1)")
        }
        return entries.isEmpty ? "No marks set" : entries.joined(separator: "  ")
    }

    /// `:delm a b`, `:delm a-d`, `:delm!` (every lowercase mark).
    private func deleteMarks(_ arguments: String, all: Bool) {
        var current = marks
        if all {
            current = current.filter { !($0.key.isASCII && $0.key.isLowercase) }
        }
        let characters = Array(arguments.filter { !$0.isWhitespace })
        var index = 0
        while index < characters.count {
            let first = characters[index]
            var names: [Character] = [first]
            if index + 2 < characters.count, characters[index + 1] == "-",
               let low = first.asciiValue, let high = characters[index + 2].asciiValue, low <= high {
                names = (low...high).map { Character(UnicodeScalar($0)) }
                index += 2
            }
            for name in names {
                current[name] = nil
                if IDEVimFileMarks.isFileMark(name) { fileMarks.remove(name) }
            }
            index += 1
        }
        marks = current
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
            replacement = IDEVimRegex.expandTilde(part(), previous: lastSubstitute?.replacement)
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

    /// Replaces the matches that start on `rows`: the first on each line, or all of them with
    /// `g`. A pattern can span lines (`\n`, `\_s`), so `:%s/,\n/, /` joins lines.
    func performSubstitute(rows: ClosedRange<Int>, pattern: String, replacement: String, flags: String) {
        let converted = IDEVimRegex.pattern(from: pattern)
        var caseSensitive = converted.caseSensitive ?? searchIsCaseSensitive(pattern)
        if flags.contains("i") { caseSensitive = false }
        if flags.contains("I") { caseSensitive = true }
        guard let regex = try? NSRegularExpression(pattern: converted.icu, options: converted.options(caseSensitive: caseSensitive)) else {
            message = "Invalid pattern: \(pattern)"
            return
        }
        let template = IDEVimRegex.Replacement(replacement)
        let global = flags.contains("g")
        let firstRow = min(rows.lowerBound, buffer.lastRow)
        let lastRow = min(rows.upperBound, buffer.lastRow)
        let start = buffer.lineStart(firstRow)
        // A match has to start on the rows, but may run past them when the pattern holds a line
        // break; otherwise the text ends with the last row's line break.
        let spansLines = converted.icu.contains("\\n") || converted.icu.contains("\\s")
        let end = spansLines ? buffer.length : buffer.lineEnd(lastRow)
        let text = buffer.text(in: NSRange(location: start, length: end - start)) as NSString
        let lastStart = buffer.lineContentEnd(lastRow) - start
        var edits: [(range: NSRange, text: String)] = []
        var changedRows: [Int] = []
        var consumedTo = 0
        var matches: [NSTextCheckingResult] = []
        let startGroup = converted.startGroup
        regex.enumerateMatches(in: text as String, options: [], range: NSRange(location: 0, length: text.length)) { match, _, stop in
            guard let match else { return }
            if IDEVimRegex.matchRange(match, startGroup: startGroup).location > lastStart {
                stop.pointee = true
                return
            }
            matches.append(match)
        }
        for match in matches {
            let range = IDEVimRegex.matchRange(match, startGroup: startGroup)
            guard range.location >= consumedTo else { continue }
            let row = buffer.row(at: start + range.location)
            if !global, changedRows.last == row { continue }
            // A later match can't start inside text an earlier one replaces.
            consumedTo = range.location + range.length
            edits.append((NSRange(location: start + range.location, length: range.length),
                          template.apply(to: match, in: text, pattern: converted)))
            if changedRows.last != row { changedRows.append(row) }
        }
        guard !edits.isEmpty else {
            message = "Pattern not found: \(pattern)"
            return
        }
        if flags.contains("n") {
            message = "\(edits.count) match\(edits.count == 1 ? "" : "es") on \(changedRows.count) line\(changedRows.count == 1 ? "" : "s")"
            return
        }
        if mode.isVisual { exitVisual() }
        // Where the last match ends up once the earlier replacements have moved it.
        let shift = edits.dropLast().reduce(0) { $0 + ($1.text as NSString).length - $1.range.length }
        let lastLocation = edits[edits.count - 1].range.location + shift
        buffer.replace(edits)
        setMark("'", at: cursor)
        setCursor(buffer.firstNonBlank(buffer.row(at: min(lastLocation, buffer.length))))
        if edits.count > 1 {
            message = "\(edits.count) substitutions on \(changedRows.count) line\(changedRows.count == 1 ? "" : "s")"
        }
    }

    // MARK: - Other ex commands

    /// `:normal keys` on each row: the keys run from the row's start, then any insert ends.
    /// With `:normal!` the keys aren't mapped.
    func runNormal(rows: ClosedRange<Int>, keys: String, noremap: Bool = false) {
        let parsed = IDEVimKey.parse(keys)
        guard !parsed.isEmpty else { return }
        if noremap { mappingSuppressed += 1 }
        defer { if noremap { mappingSuppressed -= 1 } }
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
                flushPendingMapping()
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
}
