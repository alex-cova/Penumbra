import Foundation

/// Vim's search patterns turned into ICU regular expressions, and the replacement strings of
/// `:s` applied to matches.
enum IDEVimRegex {
    struct Pattern: Equatable {
        var icu: String
        /// nil: no `\c` / `\C` in the pattern, so the caller's default applies.
        var caseSensitive: Bool?
        /// With `\zs`, the text before it is wrapped in this capturing group, and the match
        /// starts where the group ends. The pattern's own groups then come one number later.
        var startGroup: Int?

        /// What the pattern's `\1` is in the ICU expression.
        var groupShift: Int { startGroup == nil ? 0 : 1 }

        /// Options to compile `icu` with: `^` and `$` match at every line, as in Vim.
        func options(caseSensitive sensitive: Bool) -> NSRegularExpression.Options {
            sensitive ? [.anchorsMatchLines] : [.anchorsMatchLines, .caseInsensitive]
        }
    }

    /// The part of a match Vim calls the match: after `\zs`, before `\ze`.
    static func matchRange(_ match: NSTextCheckingResult, startGroup: Int?) -> NSRange {
        guard let startGroup, startGroup < match.numberOfRanges else { return match.range }
        let prefix = match.range(at: startGroup)
        guard prefix.location != NSNotFound else { return match.range }
        let start = prefix.location + prefix.length
        return NSRange(location: start, length: max(0, match.range.location + match.range.length - start))
    }

    private enum Magic { case veryMagic, magic, veryNoMagic }

    /// Converts a Vim pattern. In Vim's default ("magic") syntax `(`, `)`, `|`, `+`, `?`, `{` and
    /// `}` are literal and their backslashed forms are the operators; `\v` makes them operators
    /// unescaped and `\V` makes even `.`, `*` and `[` literal. `\<` and `\>` are word boundaries,
    /// `\{n,m}` and `\{-}` counts, `\%(` a group that isn't numbered, `\zs` and `\ze` where the
    /// match starts and ends. `\s` is a space or a tab and `[^x]` never matches a line break, as
    /// in Vim; `\n`, `\_s`, `\_.` and `\_[…]` do.
    static func pattern(from vim: String) -> Pattern {
        let characters = Array(vim)
        var result = ""
        var caseSensitive: Bool?
        var magic = Magic.magic
        var index = 0
        // Where `\zs` and `\ze` were, as UTF-8 offsets into `result`.
        var zsPosition: Int?
        var zePosition: Int?
        // `\zs` wraps what comes before it in group 1, so backreferences move up by one.
        let shift = vim.contains("\\zs") ? 1 : 0

        func emitLiteral(_ character: Character) {
            result += NSRegularExpression.escapedPattern(for: String(character))
        }

        /// `[…]`, from just after the `[`. A negated class gets `\n` so it stays on one line,
        /// unless `withNewline` (`\_[…]`) adds the line break instead.
        func emitBracket(withNewline: Bool) {
            var body = ""
            var negated = false
            let opening = index
            if index < characters.count, characters[index] == "^" {
                negated = true
                index += 1
            }
            var first = true
            var closed = false
            while index < characters.count {
                let character = characters[index]
                if character == "]" && !first {
                    index += 1
                    closed = true
                    break
                }
                first = false
                if character == "[", index + 1 < characters.count, characters[index + 1] == ":" {
                    // `[:alpha:]` and friends, which ICU knows too.
                    var probe = index + 2
                    while probe + 1 < characters.count, !(characters[probe] == ":" && characters[probe + 1] == "]") {
                        probe += 1
                    }
                    if probe + 1 < characters.count {
                        body += String(characters[index..<(probe + 2)])
                        index = probe + 2
                        continue
                    }
                }
                if character == "\\", index + 1 < characters.count {
                    let next = characters[index + 1]
                    index += 2
                    switch next {
                    case "n": body += "\\n"
                    case "t": body += "\\t"
                    case "r": body += "\\r"
                    case "e": body += "\\x{1b}"
                    case "d": body += "\\d"
                    case "s": body += " \\t"
                    case "w": body += "0-9A-Za-z_"
                    default: body += "\\" + String(next)
                    }
                    continue
                }
                switch character {
                case "[", "]", "&", "~", "{", "}":
                    body += "\\" + String(character)
                default:
                    body.append(character)
                }
                index += 1
            }
            guard closed else {
                // No closing bracket: Vim matches a literal `[`.
                index = opening
                result += "\\["
                return
            }
            if negated {
                result += "[^" + body + (withNewline ? "" : "\\n") + "]"
            } else if withNewline {
                result += "(?:[" + body + "]|\\n)"
            } else {
                result += "[" + body + "]"
            }
        }

        /// `\{…}`, from just after the `{`: `n`, `n,m`, `n,`, `,m`, empty for `*`, `-` for lazy.
        func emitBraces() {
            var inside = ""
            while index < characters.count {
                let character = characters[index]
                index += 1
                if character == "\\", index < characters.count, characters[index] == "}" {
                    index += 1
                    break
                }
                if character == "}" { break }
                inside.append(character)
            }
            var lazy = false
            if inside.hasPrefix("-") {
                lazy = true
                inside.removeFirst()
            }
            let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            let quantifier: String
            if inside.isEmpty {
                quantifier = "*"
            } else if parts.count == 1 {
                quantifier = "{\(Int(parts[0]) ?? 0)}"
            } else {
                let low = Int(parts[0]) ?? 0
                if let high = Int(parts[1]) {
                    quantifier = "{\(min(low, high)),\(max(low, high))}"
                } else {
                    quantifier = "{\(low),}"
                }
            }
            result += quantifier + (lazy ? "?" : "")
        }

        /// What an operator means, whichever form (escaped or not) the magic level gives it.
        func emitOperator(_ character: Character) {
            switch character {
            case "(": result += "("
            case ")": result += ")"
            case "|": result += "|"
            case "+": result += "+"
            case "?", "=": result += "?"
            case "{": emitBraces()
            case "<", ">": result += "\\b"
            case ".": result += "."
            case "*": result += "*"
            case "[": emitBracket(withNewline: false)
            default: emitLiteral(character)
            }
        }

        /// Whether `character` is an operator when written without a backslash.
        func unescapedIsOperator(_ character: Character) -> Bool {
            switch magic {
            case .veryMagic: return "()|+?={<>.*[".contains(character)
            case .magic: return ".*[".contains(character)
            case .veryNoMagic: return false
            }
        }

        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                let next = characters[index + 1]
                index += 2
                switch next {
                case "c": caseSensitive = false
                case "C": caseSensitive = true
                case "v": magic = .veryMagic
                case "m", "M": magic = .magic
                case "V": magic = .veryNoMagic
                case "n": result += "\\n"
                case "t": result += "\\t"
                case "r": result += "\\r"
                case "e": result += "\\x{1b}"
                case "s": result += "[ \\t]"
                case "S": result += "[^ \\t\\n]"
                case "d", "D", "w", "W": result += "\\\(next)"
                case "a": result += "[A-Za-z]"
                case "A": result += "[^A-Za-z\\n]"
                case "l": result += "[a-z]"
                case "L": result += "[^a-z\\n]"
                case "u": result += "[A-Z]"
                case "U": result += "[^A-Z\\n]"
                case "x": result += "[0-9A-Fa-f]"
                case "X": result += "[^0-9A-Fa-f\\n]"
                case "o": result += "[0-7]"
                case "h": result += "[A-Za-z_]"
                case "i", "k", "f", "p": result += "[^ \\t\\n]"
                case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                    result += "\\\(Int(String(next))! + shift)"
                case "_":
                    // `\_s`, `\_.`, `\_[…]`: the same class, or a line break.
                    guard index < characters.count else { break }
                    let kind = characters[index]
                    index += 1
                    switch kind {
                    case ".": result += "[\\s\\S]"
                    case "[": emitBracket(withNewline: true)
                    case "s": result += "\\s"
                    case "^": result += "^"
                    case "$": result += "$"
                    default: result += "(?:\\\(kind)|\\n)"
                    }
                case "z":
                    guard index < characters.count else { break }
                    let kind = characters[index]
                    index += 1
                    if kind == "s" { zsPosition = result.utf8.count }
                    if kind == "e" { zePosition = result.utf8.count }
                case "%":
                    // `\%(` is a group without a number, `\%^` and `\%$` the ends of the file;
                    // other `\%` atoms aren't supported.
                    guard index < characters.count else { break }
                    let kind = characters[index]
                    index += 1
                    switch kind {
                    case "(": result += "(?:"
                    case "^": result += "\\A"
                    case "$": result += "\\z"
                    default: emitLiteral(kind)
                    }
                default:
                    if magic == .veryMagic {
                        emitLiteral(next)
                    } else if magic == .magic, "()|+?={<>".contains(next) {
                        emitOperator(next)
                    } else if magic == .veryNoMagic, "()|+?={<>.*[".contains(next) {
                        emitOperator(next)
                    } else {
                        emitLiteral(next)
                    }
                }
                continue
            }
            index += 1
            if character == "^" || character == "$" {
                // Anchors, at every line as ICU's multiline mode has them.
                result.append(character)
            } else if unescapedIsOperator(character) {
                emitOperator(character)
            } else {
                emitLiteral(character)
            }
        }

        func split(_ offset: Int) -> (String, String) {
            let bytes = Array(result.utf8)
            return (String(decoding: bytes[..<offset], as: UTF8.self), String(decoding: bytes[offset...], as: UTF8.self))
        }
        var startGroup: Int?
        if let zePosition, zsPosition.map({ $0 <= zePosition }) ?? true {
            let (before, after) = split(zePosition)
            result = before + "(?=" + after + ")"
        }
        if let zsPosition {
            let (before, after) = split(zsPosition)
            result = "(" + before + ")" + after
            startGroup = 1
        }
        return Pattern(icu: result, caseSensitive: caseSensitive, startGroup: startGroup)
    }

    /// The Vim pattern `*` and `#` search for: the word, between `\<` and `\>` when it is made of
    /// word characters.
    static func vimWordPattern(_ word: String, whole: Bool) -> String {
        var escaped = ""
        for character in word {
            if "\\/.*$^~[]".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return whole ? "\\<\(escaped)\\>" : escaped
    }

    /// Replaces each unescaped `~` in a `:s` replacement with the previous replacement, as Vim
    /// does before it remembers the new one.
    static func expandTilde(_ replacement: String, previous: String?) -> String {
        guard replacement.contains("~") else { return replacement }
        var result = ""
        var escaped = false
        for character in replacement {
            if escaped {
                result.append("\\")
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "~" {
                result += previous ?? ""
            } else {
                result.append(character)
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    /// A `:s` replacement: `&` and `\0` are the whole match, `\1`…`\9` the groups, `\r` and `\n`
    /// a line break, `\t` a tab, `\&` a literal `&`, and `\u` `\l` (next character) and `\U` `\L`
    /// (until `\e` or `\E`) change case.
    struct Replacement: Equatable {
        enum Part: Equatable {
            case literal(String)
            case group(Int)
            case upperNext, lowerNext, upperAll, lowerAll, endCase
        }

        var parts: [Part]

        init(_ vim: String) {
            var parts: [Part] = []
            var literal = ""
            func flush() {
                if !literal.isEmpty { parts.append(.literal(literal)) }
                literal = ""
            }
            let characters = Array(vim)
            var index = 0
            while index < characters.count {
                let character = characters[index]
                index += 1
                if character == "\\", index < characters.count {
                    let next = characters[index]
                    index += 1
                    switch next {
                    case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
                        flush()
                        parts.append(.group(Int(String(next))!))
                    case "n", "r": literal += "\n"
                    case "t": literal += "\t"
                    case "u": flush(); parts.append(.upperNext)
                    case "l": flush(); parts.append(.lowerNext)
                    case "U": flush(); parts.append(.upperAll)
                    case "L": flush(); parts.append(.lowerAll)
                    case "e", "E": flush(); parts.append(.endCase)
                    default: literal.append(next)
                    }
                    continue
                }
                if character == "&" {
                    flush()
                    parts.append(.group(0))
                } else {
                    literal.append(character)
                }
            }
            flush()
            self.parts = parts
        }

        /// The text that replaces `match` in `text`.
        func apply(to match: NSTextCheckingResult, in text: NSString, pattern: Pattern) -> String {
            var output = ""
            var next: Bool?
            var all: Bool?
            func append(_ piece: String) {
                for character in piece {
                    var string = String(character)
                    if let upper = next {
                        string = upper ? string.uppercased() : string.lowercased()
                        next = nil
                    } else if let upper = all {
                        string = upper ? string.uppercased() : string.lowercased()
                    }
                    output += string
                }
            }
            for part in parts {
                switch part {
                case .literal(let string):
                    append(string)
                case .group(let number):
                    let range: NSRange
                    if number == 0 {
                        range = IDEVimRegex.matchRange(match, startGroup: pattern.startGroup)
                    } else {
                        let index = number + pattern.groupShift
                        range = index < match.numberOfRanges ? match.range(at: index) : NSRange(location: NSNotFound, length: 0)
                    }
                    if range.location != NSNotFound { append(text.substring(with: range)) }
                case .upperNext: next = true
                case .lowerNext: next = false
                case .upperAll: all = true
                case .lowerAll: all = false
                case .endCase: all = nil
                }
            }
            return output
        }
    }
}
