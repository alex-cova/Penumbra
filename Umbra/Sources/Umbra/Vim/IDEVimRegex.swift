import Foundation

/// Vim's search patterns ("magic" syntax) turned into ICU regular expressions, and the
/// replacement strings of `:s` turned into NSRegularExpression templates.
enum IDEVimRegex {
    struct Pattern: Equatable {
        var icu: String
        /// nil: no `\c` / `\C` in the pattern, so the caller's default applies.
        var caseSensitive: Bool?
    }

    /// Converts a Vim pattern. In Vim's default syntax `(`, `)`, `|`, `+`, `?`, `{` and `}` are
    /// literal and their backslashed forms are the operators; `\<` and `\>` are word boundaries.
    static func pattern(from vim: String) -> Pattern {
        var result = ""
        var caseSensitive: Bool?
        let characters = Array(vim)
        var index = 0
        var inBracket = false
        while index < characters.count {
            let character = characters[index]
            if inBracket {
                result.append(character)
                if character == "\\", index + 1 < characters.count {
                    result.append(characters[index + 1])
                    index += 2
                    continue
                }
                if character == "]" { inBracket = false }
                index += 1
                continue
            }
            if character == "\\", index + 1 < characters.count {
                let next = characters[index + 1]
                index += 2
                switch next {
                case "<", ">": result += "\\b"
                case "(", ")", "|", "+", "?", "{", "}", "=": result.append(next == "=" ? "?" : next)
                case "c": caseSensitive = false
                case "C": caseSensitive = true
                case "n": result += "\\n"
                case "t": result += "\\t"
                case "s", "S", "d", "D", "w", "W", "b", ".", "*", "[", "]", "/", "\\", "^", "$", "1", "2", "3", "4", "5", "6", "7", "8", "9":
                    result += "\\\(next)"
                case "a": result += "[A-Za-z]"
                case "l": result += "[a-z]"
                case "u": result += "[A-Z]"
                case "x": result += "[0-9A-Fa-f]"
                case "h": result += "[A-Za-z_]"
                case "_":
                    // `\_s` and friends: the class or a line break. Only `\_s` and `\_.` are common.
                    if index < characters.count {
                        let kind = characters[index]
                        index += 1
                        result += kind == "." ? "[\\s\\S]" : "[\\\(kind)\\n]"
                    }
                default:
                    result += NSRegularExpression.escapedPattern(for: String(next))
                }
                continue
            }
            switch character {
            case "(", ")", "|", "+", "?", "{", "}":
                result += "\\\(character)"
            case "[":
                inBracket = true
                result.append(character)
            case "~":
                result += "~"
            default:
                result.append(character)
            }
            index += 1
        }
        return Pattern(icu: result, caseSensitive: caseSensitive)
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

    /// Converts a `:s` replacement: `&` and `\0` are the whole match, `\1`…`\9` the groups,
    /// `\n` and `\r` a line break, `\&` a literal `&`. `$` is escaped for the template.
    static func template(from vim: String) -> String {
        var result = ""
        let characters = Array(vim)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                let next = characters[index + 1]
                index += 2
                switch next {
                case "0": result += "$0"
                case "1", "2", "3", "4", "5", "6", "7", "8", "9": result += "$\(next)"
                case "n", "r": result += "\n"
                case "t": result += "\t"
                case "&": result += "&"
                case "\\": result += "\\\\"
                case "$": result += "\\$"
                default: result.append(next)
                }
                continue
            }
            switch character {
            case "&": result += "$0"
            case "$": result += "\\$"
            default: result.append(character)
            }
            index += 1
        }
        return result
    }
}
