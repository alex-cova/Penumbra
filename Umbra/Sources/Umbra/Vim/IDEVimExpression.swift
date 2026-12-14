import Foundation

/// The small part of Vim script that `<expr>` mappings use: numbers and strings, `v:count`,
/// `v:count1`, `v:register`, `v:searchforward`, `&ignorecase`, comparisons (`==`, `!=`, `<`,
/// `>`, `=~`, with `#` or `?`), `&&`, `||`, `!`, `?:`, `.`/`..`, arithmetic, `str[i]`, and the
/// functions `mode()`, `col()`, `line()`, `getline()`, `pumvisible()`, `empty()`, `strlen()`,
/// `len()`, `toupper()`, `tolower()`, `repeat()`, `indent()`, `getreg()` and `exists()`.
///
/// A string's value is keys: `"\<C-n>"` and `"<C-n>"` both hold Control-N, as they do in a
/// mapping's right side in Vim.
@MainActor
enum IDEVimExpression {
    enum Value: Equatable {
        case number(Int)
        case string([IDEVimKey])

        var keys: [IDEVimKey] {
            switch self {
            case .number(let number): return String(number).map { IDEVimKey.char($0) }
            case .string(let keys): return keys
            }
        }

        /// The string as Vim's notation would write it, for comparisons and functions.
        var text: String {
            switch self {
            case .number(let number): return String(number)
            case .string(let keys): return keys.map { $0.character.map(String.init) ?? $0.description }.joined()
            }
        }

        /// A string's leading digits, as Vim reads a string used as a number.
        var number: Int {
            switch self {
            case .number(let number): return number
            case .string:
                let text = self.text.trimmingCharacters(in: .whitespaces)
                var digits = ""
                for (index, character) in text.enumerated() {
                    if character.isASCII, character.isNumber || (index == 0 && character == "-") {
                        digits.append(character)
                    } else {
                        break
                    }
                }
                return Int(digits) ?? 0
            }
        }

        var isTrue: Bool { number != 0 }
    }

    /// What an expression can read from the editor.
    @MainActor
    struct Context {
        var count: Int = 0
        var register: Character = "\""
        /// What `mode()` returns: `n`, `no`, `v`, `V`, `\<C-v>`, `i`, `R`, `c`.
        var mode: [IDEVimKey] = [.char("n")]
        /// One-based, as `line('.')` and `col('.')` give them.
        var line: Int = 1
        var column: Int = 1
        var lineCount: Int = 1
        var lineText: (Int) -> String = { _ in "" }
        var completionVisible = false
        var searchForward = true
        var ignoreCase = false
        var smartCase = false
        var leader: [IDEVimKey] = [.char("\\")]
        var registerText: (Character) -> String? = { _ in nil }
    }

    struct Failure: Error, Equatable {
        var message: String
    }

    static func evaluate(_ text: String, context: Context) throws -> Value {
        var parser = Parser(characters: Array(text), context: context)
        let value = try parser.ternary()
        parser.skipBlanks()
        guard parser.index == parser.characters.count else {
            throw Failure(message: "Trailing characters: \(String(parser.characters[parser.index...]))")
        }
        return value
    }

    /// Reads the characters of a string literal as keys: `<Name>` is the key it names.
    static func keys(fromLiteral characters: [Character], leader: [IDEVimKey]) -> [IDEVimKey] {
        var keys: [IDEVimKey] = []
        var index = 0
        while index < characters.count {
            if characters[index] == "<", let close = characters[index...].firstIndex(of: ">"), close > index + 1 {
                let name = String(characters[(index + 1)..<close])
                if name.lowercased() == "leader" {
                    keys += leader
                    index = close + 1
                    continue
                }
                if let key = IDEVimKey.key(named: name) {
                    keys.append(key)
                    index = close + 1
                    continue
                }
            }
            keys.append(.char(characters[index]))
            index += 1
        }
        return keys
    }

    @MainActor
    private struct Parser {
        let characters: [Character]
        let context: Context
        var index = 0

        init(characters: [Character], context: Context) {
            self.characters = characters
            self.context = context
        }

        var current: Character? { index < characters.count ? characters[index] : nil }

        mutating func skipBlanks() {
            while let character = current, character == " " || character == "\t" { index += 1 }
        }

        mutating func take(_ token: String) -> Bool {
            skipBlanks()
            let tokenCharacters = Array(token)
            guard index + tokenCharacters.count <= characters.count,
                  Array(characters[index..<(index + tokenCharacters.count)]) == tokenCharacters else { return false }
            index += tokenCharacters.count
            return true
        }

        mutating func expect(_ token: String) throws {
            guard take(token) else { throw Failure(message: "Missing \(token)") }
        }

        mutating func ternary() throws -> Value {
            let condition = try or()
            guard take("?") else { return condition }
            let yes = try ternary()
            try expect(":")
            let no = try ternary()
            return condition.isTrue ? yes : no
        }

        mutating func or() throws -> Value {
            var value = try and()
            while take("||") {
                let right = try and()
                value = .number(value.isTrue || right.isTrue ? 1 : 0)
            }
            return value
        }

        mutating func and() throws -> Value {
            var value = try comparison()
            while take("&&") {
                let right = try comparison()
                value = .number(value.isTrue && right.isTrue ? 1 : 0)
            }
            return value
        }

        mutating func comparison() throws -> Value {
            let left = try concatenation()
            let operators = ["==", "!=", ">=", "<=", "=~", "!~", ">", "<", "is", "isnot"]
            skipBlanks()
            for op in operators.sorted(by: { $0.count > $1.count }) where take(op) {
                var ignoreCase = context.ignoreCase
                if take("#") { ignoreCase = false } else if take("?") { ignoreCase = true }
                let right = try concatenation()
                return .number(compare(left, right, op: op, ignoreCase: ignoreCase) ? 1 : 0)
            }
            return left
        }

        func compare(_ left: Value, _ right: Value, op: String, ignoreCase: Bool) -> Bool {
            if op == "=~" || op == "!~" {
                let converted = IDEVimRegex.pattern(from: right.text)
                let sensitive = converted.caseSensitive ?? !ignoreCase
                let regex = try? NSRegularExpression(pattern: converted.icu, options: converted.options(caseSensitive: sensitive))
                let subject = left.text
                let found = regex?.firstMatch(in: subject, range: NSRange(location: 0, length: (subject as NSString).length)) != nil
                return op == "=~" ? found : !found
            }
            let order: ComparisonResult
            if case .number(let a) = left, case .number(let b) = right {
                order = a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
            } else if case .number = left {
                let b = right.number
                order = left.number < b ? .orderedAscending : (left.number > b ? .orderedDescending : .orderedSame)
            } else if case .number = right {
                let a = left.number
                order = a < right.number ? .orderedAscending : (a > right.number ? .orderedDescending : .orderedSame)
            } else {
                order = ignoreCase
                    ? left.text.caseInsensitiveCompare(right.text)
                    : left.text.compare(right.text, options: .literal)
            }
            switch op {
            case "==", "is": return order == .orderedSame
            case "!=", "isnot": return order != .orderedSame
            case ">": return order == .orderedDescending
            case "<": return order == .orderedAscending
            case ">=": return order != .orderedAscending
            case "<=": return order != .orderedDescending
            default: return false
            }
        }

        mutating func concatenation() throws -> Value {
            var value = try additive()
            while true {
                skipBlanks()
                // `.` joins strings, `..` too; a `.` right before a digit belongs to a number.
                guard current == "." else { return value }
                index += 1
                if current == "." { index += 1 }
                let right = try additive()
                value = .string(value.keys + right.keys)
            }
        }

        mutating func additive() throws -> Value {
            var value = try multiplicative()
            while true {
                if take("+") {
                    value = .number(value.number + (try multiplicative()).number)
                } else if peekMinus() {
                    index += 1
                    value = .number(value.number - (try multiplicative()).number)
                } else {
                    return value
                }
            }
        }

        mutating func peekMinus() -> Bool {
            skipBlanks()
            return current == "-"
        }

        mutating func multiplicative() throws -> Value {
            var value = try unary()
            while true {
                if take("*") {
                    value = .number(value.number * (try unary()).number)
                } else if take("/") {
                    let divisor = (try unary()).number
                    value = .number(divisor == 0 ? 0 : value.number / divisor)
                } else if take("%") {
                    let divisor = (try unary()).number
                    value = .number(divisor == 0 ? 0 : value.number % divisor)
                } else {
                    return value
                }
            }
        }

        mutating func unary() throws -> Value {
            if take("!") { return .number(try unary().isTrue ? 0 : 1) }
            if take("-") { return .number(-(try unary()).number) }
            if take("+") { return .number((try unary()).number) }
            var value = try primary()
            while take("[") {
                let start = try ternary()
                var end: Value?
                if take(":") { end = try ternary() }
                try expect("]")
                let keys = value.keys
                if let end {
                    let low = max(0, start.number)
                    let high = min(keys.count - 1, end.number < 0 ? keys.count + end.number : end.number)
                    value = .string(low <= high ? Array(keys[low...high]) : [])
                } else {
                    let position = start.number
                    value = .string(position >= 0 && position < keys.count ? [keys[position]] : [])
                }
            }
            return value
        }

        mutating func primary() throws -> Value {
            skipBlanks()
            guard let character = current else { throw Failure(message: "Missing value") }
            if character == "(" {
                index += 1
                let value = try ternary()
                try expect(")")
                return value
            }
            if character.isASCII, character.isNumber {
                var digits = ""
                while let digit = current, digit.isASCII, digit.isNumber {
                    digits.append(digit)
                    index += 1
                }
                return .number(Int(digits) ?? 0)
            }
            if character == "'" { return .string(singleQuoted()) }
            if character == "\"" { return .string(doubleQuoted()) }
            if character == "&" {
                index += 1
                if take("l:") || take("g:") {}
                return .number(option(name()) ?? 0)
            }
            let identifier = name()
            guard !identifier.isEmpty else { throw Failure(message: "Invalid expression") }
            if take("(") {
                var arguments: [Value] = []
                if !take(")") {
                    repeat { arguments.append(try ternary()) } while take(",")
                    try expect(")")
                }
                return try call(identifier, arguments)
            }
            return try variable(identifier)
        }

        mutating func name() -> String {
            var name = ""
            while let character = current, character.isLetter || character.isNumber || character == "_" || character == ":" {
                name.append(character)
                index += 1
            }
            return name
        }

        mutating func singleQuoted() -> [IDEVimKey] {
            index += 1
            var characters: [Character] = []
            while let character = current {
                index += 1
                if character == "'" {
                    if current == "'" {
                        characters.append("'")
                        index += 1
                        continue
                    }
                    break
                }
                characters.append(character)
            }
            return IDEVimExpression.keys(fromLiteral: characters, leader: context.leader)
        }

        mutating func doubleQuoted() -> [IDEVimKey] {
            index += 1
            var keys: [IDEVimKey] = []
            var pending: [Character] = []
            func flush() {
                keys += IDEVimExpression.keys(fromLiteral: pending, leader: context.leader)
                pending = []
            }
            while let character = current {
                index += 1
                if character == "\"" { break }
                guard character == "\\", let next = current else {
                    pending.append(character)
                    continue
                }
                index += 1
                switch next {
                case "n", "r":
                    flush()
                    keys.append(.enter)
                case "t":
                    flush()
                    keys.append(.special(.tab))
                case "e":
                    flush()
                    keys.append(.escape)
                case "<":
                    // `\<C-n>`: a key by name.
                    if let close = characters[index...].firstIndex(of: ">"),
                       let key = IDEVimKey.key(named: String(characters[index..<close])) {
                        flush()
                        keys.append(key)
                        index = close + 1
                    } else {
                        pending.append("<")
                    }
                default:
                    // `\\`, `\"` and anything else: the character itself, never a key name.
                    flush()
                    keys.append(.char(next))
                }
            }
            flush()
            return keys
        }

        func option(_ name: String) -> Int? {
            switch name {
            case "ic", "ignorecase": return context.ignoreCase ? 1 : 0
            case "scs", "smartcase": return context.smartCase ? 1 : 0
            default: return nil
            }
        }

        func variable(_ name: String) throws -> Value {
            switch name {
            case "v:count": return .number(context.count)
            case "v:count1": return .number(max(1, context.count))
            case "v:register": return .string([.char(context.register)])
            case "v:searchforward": return .number(context.searchForward ? 1 : 0)
            case "v:true": return .number(1)
            case "v:false": return .number(0)
            case "mapleader", "g:mapleader": return .string(context.leader)
            default: throw Failure(message: "Undefined variable: \(name)")
            }
        }

        /// `'.'`, `'$'` or a number, as `line()` and `getline()` take them.
        func lineNumber(_ value: Value) -> Int {
            switch value.text {
            case ".": return context.line
            case "$": return context.lineCount
            default: return value.number
            }
        }

        func call(_ function: String, _ arguments: [Value]) throws -> Value {
            func argument(_ index: Int) throws -> Value {
                guard index < arguments.count else { throw Failure(message: "Not enough arguments for \(function)()") }
                return arguments[index]
            }
            func string(_ text: String) -> Value { .string(text.map { IDEVimKey.char($0) }) }
            switch function {
            case "mode":
                return .string(context.mode)
            case "pumvisible":
                return .number(context.completionVisible ? 1 : 0)
            case "line":
                return .number(lineNumber(try argument(0)))
            case "col", "virtcol":
                switch try argument(0).text {
                case ".": return .number(context.column)
                case "$": return .number((context.lineText(context.line) as NSString).length + 1)
                default: return .number(0)
                }
            case "getline":
                let number = lineNumber(try argument(0))
                guard number >= 1, number <= context.lineCount else { return string("") }
                return string(context.lineText(number))
            case "indent":
                let number = lineNumber(try argument(0))
                guard number >= 1, number <= context.lineCount else { return .number(-1) }
                return .number(context.lineText(number).prefix(while: { $0 == " " || $0 == "\t" }).count)
            case "empty":
                let value = try argument(0)
                if case .number(let number) = value { return .number(number == 0 ? 1 : 0) }
                return .number(value.keys.isEmpty ? 1 : 0)
            case "strlen", "len", "strchars":
                return .number(try argument(0).keys.count)
            case "toupper":
                return string(try argument(0).text.uppercased())
            case "tolower":
                return string(try argument(0).text.lowercased())
            case "repeat":
                let keys = try argument(0).keys
                let times = max(0, try argument(1).number)
                return .string(Array(Array(repeating: keys, count: min(times, 10_000)).joined()))
            case "getreg":
                let name = arguments.first?.text.first ?? "\""
                return string(context.registerText(name) ?? "")
            case "exists", "has":
                return .number(0)
            case "string":
                return string(try argument(0).text)
            default:
                throw Failure(message: "Unknown function: \(function)")
            }
        }
    }
}
