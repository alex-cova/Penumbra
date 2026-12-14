import Foundation

/// The modes a mapping can be made for: `:nmap`, `:vmap`/`:xmap`, `:omap`, `:imap`, `:cmap`.
enum IDEVimMapMode: Hashable, CaseIterable, Sendable {
    case normal, visual, operatorPending, insert, commandLine

    var letter: String {
        switch self {
        case .normal: return "n"
        case .visual: return "x"
        case .operatorPending: return "o"
        case .insert: return "i"
        case .commandLine: return "c"
        }
    }
}

/// What every editor's Vim mode shares besides registers and file marks: key mappings, the
/// leader key and the options `:set` changes. `~/.umbravimrc` (or `~/.config/umbra/vimrc`)
/// fills it when Vim mode turns on; `:map`, `:let mapleader` and `:set` change it live.
@MainActor
final class IDEVimConfiguration {
    struct Mapping: Equatable {
        var lhs: [IDEVimKey]
        var rhs: [IDEVimKey]
        /// `:noremap` and friends: the right-hand side's keys are not mapped again.
        var noremap: Bool
        /// `<nowait>`: runs as soon as it matches, without waiting for a longer mapping.
        var nowait: Bool
        /// `<expr>`: the right side is an expression whose value is the keys to run.
        var expression: String?

        init(lhs: [IDEVimKey], rhs: [IDEVimKey], noremap: Bool, nowait: Bool, expression: String? = nil) {
            self.lhs = lhs
            self.rhs = rhs
            self.noremap = noremap
            self.nowait = nowait
            self.expression = expression
        }
    }

    private var tables: [IDEVimMapMode: [[IDEVimKey]: Mapping]] = [:]
    /// What `<Leader>` stands for when a mapping is made. Vim's default is a backslash.
    var leader: [IDEVimKey] = [.char("\\")]
    /// `timeoutlen`: how long a key that starts a longer mapping waits for the rest.
    var timeoutLength: Duration = .milliseconds(1000)
    /// `timeout`: with it off, a started mapping waits for the next key however long it takes.
    var timeoutEnabled = true
    var ignoreCase = false
    var smartCase = false

    // MARK: - Mappings

    func isEmpty(_ mode: IDEVimMapMode) -> Bool {
        tables[mode]?.isEmpty ?? true
    }

    /// Whether a mapping in `mode` starts with `keys` (or is them).
    func hasMapping(startingWith keys: [IDEVimKey], in mode: IDEVimMapMode) -> Bool {
        guard let table = tables[mode] else { return false }
        return table.keys.contains { $0.starts(with: keys) }
    }

    /// The mapping `keys` make in `mode`, and whether a longer one starts with them.
    func lookup(_ keys: [IDEVimKey], in mode: IDEVimMapMode) -> (exact: Mapping?, longer: Bool) {
        guard let table = tables[mode], !table.isEmpty else { return (nil, false) }
        let exact = table[keys]
        if exact?.nowait == true { return (exact, false) }
        let longer = table.keys.contains { $0.count > keys.count && $0.starts(with: keys) }
        return (exact, longer)
    }

    func set(_ mapping: Mapping, in modes: [IDEVimMapMode]) {
        for mode in modes {
            tables[mode, default: [:]][mapping.lhs] = mapping
        }
    }

    /// Returns whether a mapping was removed from any of `modes`.
    @discardableResult
    func remove(_ lhs: [IDEVimKey], in modes: [IDEVimMapMode]) -> Bool {
        var removed = false
        for mode in modes where tables[mode]?.removeValue(forKey: lhs) != nil {
            removed = true
        }
        return removed
    }

    func clear(_ modes: [IDEVimMapMode]) {
        for mode in modes {
            tables[mode] = [:]
        }
    }

    /// Forgets every mapping and option, before the vimrc is read again.
    func reset() {
        tables = [:]
        leader = [.char("\\")]
        timeoutLength = .milliseconds(1000)
        timeoutEnabled = true
        ignoreCase = false
        smartCase = false
    }

    /// `:nmap` with no mapping given: the mappings of `modes` whose left side starts with
    /// `prefix`, as one line for the status bar.
    func listing(_ modes: [IDEVimMapMode], prefix: [IDEVimKey]) -> String {
        var lines: [String] = []
        for mode in modes {
            for mapping in (tables[mode] ?? [:]).values where mapping.lhs.starts(with: prefix) {
                let lhs = IDEVimKey.notation(mapping.lhs)
                let rhs = mapping.expression.map { "<expr> " + $0 }
                    ?? (mapping.rhs.isEmpty ? "<Nop>" : IDEVimKey.notation(mapping.rhs))
                lines.append("\(mode.letter) \(lhs) \(mapping.noremap ? "*" : "")\(rhs)")
            }
        }
        return lines.isEmpty ? "No mapping found" : lines.sorted().joined(separator: "  ")
    }

    /// Whether a search for `pattern` tells case apart: always without `ignorecase`, and with
    /// `smartcase` too when the pattern has a capital letter (one not after a backslash).
    func searchIsCaseSensitive(_ pattern: String) -> Bool {
        guard ignoreCase else { return true }
        guard smartCase else { return false }
        var escaped = false
        for character in pattern {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character.isUppercase {
                return true
            }
        }
        return false
    }

    // MARK: - Commands

    /// Runs `:map` and its family, `:let mapleader`, `:set` and the like. Returns nil when
    /// `name` is not one of them, else the message to show ("" for none).
    func run(name: String, bang: Bool, arguments: String) -> String? {
        if name == "let" {
            return letCommand(arguments)
        }
        if name == "se" || name == "set" {
            return setOptions(arguments)
        }
        guard let command = Self.mapCommand(name: name, bang: bang) else { return nil }
        switch command.kind {
        case .clear:
            clear(command.modes)
            return ""
        case .unmap:
            guard !arguments.isEmpty else { return "Argument required" }
            guard let lhs = keys(arguments.trimmingCharacters(in: .whitespaces)) else {
                return "Unsupported key in \(arguments)"
            }
            return remove(lhs, in: command.modes) ? "" : "No such mapping"
        case .map(let noremap):
            return map(arguments, modes: command.modes, noremap: noremap)
        }
    }

    enum MapKind: Equatable {
        case map(noremap: Bool)
        case unmap
        case clear
    }

    /// Reads a mapping command's name: an optional mode letter (`n`, `v`, `x`, `o`, `i`, `c`)
    /// before `map`, `noremap`, `unmap` or `mapclear`, each as short as Vim allows (`nn`, `vu`,
    /// `ino`). `map!` and `noremap!` are for insert and command-line mode.
    static func mapCommand(name: String, bang: Bool) -> (kind: MapKind, modes: [IDEVimMapMode])? {
        func modes(for letter: Character?) -> [IDEVimMapMode]? {
            switch letter {
            case nil: return bang ? [.insert, .commandLine] : [.normal, .visual, .operatorPending]
            case "n": return [.normal]
            case "v", "x": return [.visual]
            case "o": return [.operatorPending]
            case "i": return [.insert]
            case "c": return [.commandLine]
            default: return nil
            }
        }
        // (full word, shortest form with a mode letter, shortest form without one)
        let bases: [(String, Int, Int, MapKind)] = [
            ("mapclear", 4, 4, .clear),
            ("map", 1, 3, .map(noremap: false)),
            ("noremap", 1, 2, .map(noremap: true)),
            ("unmap", 1, 3, .unmap),
        ]
        for (word, withLetter, alone, kind) in bases {
            if name.count >= alone, word.hasPrefix(name) {
                return modes(for: nil).map { (kind, $0) }
            }
            guard let letter = name.first, name.count > 1 else { continue }
            let rest = name.dropFirst()
            if rest.count >= withLetter, word.hasPrefix(rest), let found = modes(for: letter) {
                // `:nmap!` is not a command; Vim only has `map!` and `noremap!`.
                return bang ? nil : (kind, found)
            }
        }
        return nil
    }

    /// `:nmap [<silent>] [<nowait>] lhs rhs`; with no rhs, lists the mappings starting with lhs.
    private func map(_ arguments: String, modes: [IDEVimMapMode], noremap: Bool) -> String {
        var text = Substring(arguments.trimmingCharacters(in: .whitespaces))
        var nowait = false
        var isExpression = false
        while text.first == "<" {
            let lower = text.lowercased()
            let special = ["<silent>", "<nowait>", "<buffer>", "<unique>", "<special>", "<script>", "<expr>"]
                .first { lower.hasPrefix($0) }
            guard let special else { break }
            if special == "<expr>" { isExpression = true }
            if special == "<nowait>" { nowait = true }
            text = text.dropFirst(special.count).drop(while: { $0 == " " || $0 == "\t" })
        }
        // The left side ends at the first blank that is not escaped with a backslash.
        var lhsText = ""
        var index = text.startIndex
        while index < text.endIndex, text[index] != " ", text[index] != "\t" {
            if text[index] == "\\", text.index(after: index) < text.endIndex, text[text.index(after: index)] == " " {
                lhsText.append(" ")
                index = text.index(index, offsetBy: 2)
                continue
            }
            lhsText.append(text[index])
            index = text.index(after: index)
        }
        let rhsText = String(text[index...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        if lhsText.isEmpty {
            return listing(modes, prefix: [])
        }
        guard let lhs = keys(lhsText), !lhs.isEmpty else { return "Unsupported key in \(lhsText)" }
        if rhsText.isEmpty {
            return listing(modes, prefix: lhs)
        }
        if isExpression {
            set(Mapping(lhs: lhs, rhs: [], noremap: noremap, nowait: nowait,
                        expression: rhsText.replacingOccurrences(of: "\\|", with: "|")), in: modes)
            return ""
        }
        let rhs: [IDEVimKey]
        if rhsText.lowercased() == "<nop>" {
            rhs = []
        } else {
            guard let parsed = keys(rhsText.replacingOccurrences(of: "\\|", with: "|")) else {
                return "Unsupported key in \(rhsText)"
            }
            rhs = parsed
        }
        set(Mapping(lhs: lhs, rhs: rhs, noremap: noremap, nowait: nowait), in: modes)
        return ""
    }

    /// Keys in Vim's notation with `<Leader>` resolved, or nil when the text names a key Umbra
    /// can't take (`<Plug>`, `<SID>`, `<F13>`…).
    func keys(_ notation: String) -> [IDEVimKey]? {
        var keys: [IDEVimKey] = []
        let characters = Array(notation)
        var index = 0
        while index < characters.count {
            if characters[index] == "<", let close = characters[index...].firstIndex(of: ">"), close > index + 1 {
                let name = String(characters[(index + 1)..<close])
                if name.lowercased() == "leader" {
                    keys.append(contentsOf: leader)
                    index = close + 1
                    continue
                }
                if let key = IDEVimKey.key(named: name) {
                    keys.append(key)
                    index = close + 1
                    continue
                }
                // A name in angle brackets that Vim would know but Umbra can't send.
                if name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), name.contains(where: \.isLetter),
                   name.count > 1 {
                    return nil
                }
            }
            keys.append(.char(characters[index]))
            index += 1
        }
        return keys
    }

    /// `:let mapleader = ","` (also `g:mapleader`, and `"\<Space>"` for a key by name).
    private func letCommand(_ arguments: String) -> String {
        let parts = arguments.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return "Invalid :let" }
        let variable = parts[0].hasPrefix("g:") ? String(parts[0].dropFirst(2)) : parts[0]
        var value = parts[1]
        guard value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote else {
            return "Invalid value for \(variable)"
        }
        value = String(value.dropFirst().dropLast())
        if quote == "\"" {
            // In double quotes `\<Space>` is a key by name and `\\` a backslash.
            value = value.replacingOccurrences(of: "\\<", with: "<").replacingOccurrences(of: "\\\\", with: "\\")
        }
        switch variable {
        case "mapleader":
            guard let keys = IDEVimKey.parse(value).nilIfEmpty else { return "Invalid value for mapleader" }
            leader = keys
            return ""
        case "maplocalleader":
            return ""
        default:
            return "Unknown variable: \(variable)"
        }
    }

    /// `:set ic`, `:set noic`, `:set smartcase`, `:set timeoutlen=500`, `:set notimeout`. Options
    /// Umbra has no use for are skipped, so a vimrc made for Vim loads; the message names them.
    private func setOptions(_ arguments: String) -> String {
        var unknown: [String] = []
        for option in arguments.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            let parts = option.split(separator: "=", maxSplits: 1)
            let name = String(parts[0])
            let value = parts.count > 1 ? String(parts[1]) : nil
            switch name {
            case "ic", "ignorecase": ignoreCase = true
            case "noic", "noignorecase": ignoreCase = false
            case "scs", "smartcase": smartCase = true
            case "noscs", "nosmartcase": smartCase = false
            case "to", "timeout": timeoutEnabled = true
            case "noto", "notimeout": timeoutEnabled = false
            case "tm", "timeoutlen":
                guard let value, let milliseconds = Int(value), milliseconds >= 0 else {
                    unknown.append(String(option))
                    continue
                }
                timeoutLength = .milliseconds(milliseconds)
            default:
                unknown.append(String(option))
            }
        }
        return unknown.isEmpty ? "" : "Unknown option: " + unknown.joined(separator: " ")
    }

    // MARK: - vimrc

    /// Runs a vimrc's lines: mappings, `let mapleader` and `set`. Comments (`"`), blank lines
    /// and commands other than those are skipped. Returns a message per line that failed.
    @discardableResult
    func source(_ text: String) -> [String] {
        var problems: [String] = []
        for (number, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            var line = Substring(rawLine.trimmingCharacters(in: .whitespaces))
            while line.first == ":" { line = line.dropFirst() }
            guard !line.isEmpty, line.first != "\"" else { continue }
            let name = String(line.prefix(while: { $0.isLetter }))
            var rest = line.dropFirst(name.count)
            var bang = false
            if rest.first == "!" {
                bang = true
                rest = rest.dropFirst()
            }
            guard let message = run(name: name, bang: bang, arguments: String(rest)) else {
                continue
            }
            if !message.isEmpty, !message.hasPrefix("Unknown option") {
                problems.append("line \(number + 1): \(message)")
            }
        }
        return problems
    }

    /// Where the vimrc is looked for, first found wins.
    nonisolated static func vimrcCandidates(home: String) -> [String] {
        [(home as NSString).appendingPathComponent(".umbravimrc"),
         (home as NSString).appendingPathComponent(".config/umbra/vimrc")]
    }
}

private extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
