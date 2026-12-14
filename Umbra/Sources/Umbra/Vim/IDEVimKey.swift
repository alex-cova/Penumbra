import Foundation

// Vim mode's model has no AppKit in it: keys come in as `IDEVimKey`, the text is reached through
// `IDEVimBuffer`, and `IDEVimEngine` decides what each key does. `IDEVimController` is the only
// part that knows about `TextView` and `NSEvent`.

/// One key as Vim mode sees it: a typed character, a special key, or a chord with Control,
/// ⌘ (`<D-…>`) or ⌥ (`<M-…>`). ⌘ and ⌥ chords and function keys only reach Vim mode when a
/// mapping uses them; otherwise they stay with the menus and the editor.
struct IDEVimKey: Hashable, Sendable, CustomStringConvertible {
    enum Special: String, Hashable, Sendable {
        case escape = "Esc"
        case enter = "CR"
        case backspace = "BS"
        case delete = "Del"
        case tab = "Tab"
        case left = "Left"
        case right = "Right"
        case up = "Up"
        case down = "Down"
        case home = "Home"
        case end = "End"
        case pageUp = "PageUp"
        case pageDown = "PageDown"
        case f1 = "F1", f2 = "F2", f3 = "F3", f4 = "F4", f5 = "F5", f6 = "F6"
        case f7 = "F7", f8 = "F8", f9 = "F9", f10 = "F10", f11 = "F11", f12 = "F12"

        static let functionKeys: [Special] = [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12]

        var isFunctionKey: Bool { Self.functionKeys.contains(self) }
    }

    /// The text the key types (one character), or "" for a special key.
    var text: String
    var special: Special?
    /// Control was held: `text` is then the lowercased letter (or `[`) the chord was made with.
    var control: Bool
    /// ⌘ was held (`<D-s>`). `text` is the key without ⌥ but with Shift (`<D-S>` for ⌘⇧S).
    var command: Bool
    /// ⌥ was held (`<M-j>`, also written `<A-j>`). `text` is the key without ⌥, not the
    /// character ⌥ would type.
    var option: Bool
    /// Shift was held with a special key (`<S-Tab>`). With a character, Shift is in `text`.
    var shift: Bool

    init(text: String, special: Special? = nil, control: Bool = false, command: Bool = false,
         option: Bool = false, shift: Bool = false) {
        self.text = text
        self.special = special
        self.control = control
        self.command = command
        self.option = option
        self.shift = shift
    }

    static func char(_ character: Character) -> IDEVimKey {
        IDEVimKey(text: String(character))
    }

    static func ctrl(_ character: Character) -> IDEVimKey {
        IDEVimKey(text: String(character).lowercased(), control: true)
    }

    static func special(_ special: Special) -> IDEVimKey {
        IDEVimKey(text: "", special: special)
    }

    static let escape = IDEVimKey.special(.escape)
    static let enter = IDEVimKey.special(.enter)
    static let backspace = IDEVimKey.special(.backspace)

    /// The plain character this key types, if it types exactly one and is not a chord.
    var character: Character? {
        guard special == nil, !control, !command, !option, text.count == 1 else { return nil }
        return text.first
    }

    /// A key Vim itself has no use for (⌘ and ⌥ chords, function keys, Shift with a special
    /// key): only a mapping can give it a meaning.
    var isMappingOnly: Bool {
        command || option || shift || (special?.isFunctionKey ?? false)
    }

    /// Escape, or one of the chords Vim treats as Escape (⌃[ and ⌃C).
    var isEscape: Bool {
        special == .escape || (control && (text == "[" || text == "c"))
    }

    var isDigit: Bool {
        guard let character, character.isASCII else { return false }
        return character.isNumber
    }

    /// Vim's notation: `x`, `<Esc>`, `<C-r>`, `<D-s>`, `<M-j>`, `<S-Tab>`, `<lt>` for a `<`.
    var description: String {
        var prefix = ""
        if control { prefix += "C-" }
        if option { prefix += "M-" }
        if command { prefix += "D-" }
        if shift { prefix += "S-" }
        if let special { return "<\(prefix)\(special.rawValue)>" }
        let base: String
        switch text {
        case "<": base = prefix.isEmpty ? "<lt>" : "lt"
        case " " where !prefix.isEmpty: base = "Space"
        default: base = text
        }
        return prefix.isEmpty ? base : "<\(prefix)\(base)>"
    }

    /// Reads keys written in Vim's notation (`"d2w"`, `"ihello<Esc>"`, `"<C-v>jj"`). Anything that
    /// is not a known `<…>` name is taken character by character.
    static func parse(_ notation: String) -> [IDEVimKey] {
        var keys: [IDEVimKey] = []
        let characters = Array(notation)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "<", let close = characters[index...].firstIndex(of: ">"), close > index + 1 {
                let name = String(characters[(index + 1)..<close])
                if let key = key(named: name) {
                    keys.append(key)
                    index = close + 1
                    continue
                }
            }
            keys.append(.char(character))
            index += 1
        }
        return keys
    }

    /// The key a `<…>` name stands for (`Esc`, `CR`, `C-r`, `D-s`, `M-j`, `S-Tab`, `F5`, `Space`,
    /// `Bar`), or nil.
    static func key(named name: String) -> IDEVimKey? {
        var rest = Substring(name)
        var control = false
        var command = false
        var option = false
        var shift = false
        // Modifiers come first, each a letter and a dash: `C-`, `D-`, `M-` or `A-`, `S-`.
        while rest.count > 2, rest.dropFirst().first == "-" {
            switch rest.first?.lowercased() {
            case "c": control = true
            case "d": command = true
            case "m", "a": option = true
            case "s": shift = true
            default: return nil
            }
            rest = rest.dropFirst(2)
        }
        // A lone character in angle brackets (`<a>`) is just those characters.
        guard control || command || option || shift || rest.count > 1 else { return nil }
        guard var key = baseKey(named: String(rest)) else { return nil }
        if key.special == nil {
            guard key.text.count == 1 else { return nil }
            if shift {
                // `<S-a>` is `A`; `<D-S-s>` is ⌘ with `S`.
                key.text = key.text.uppercased()
                shift = false
            }
            if control {
                key.text = key.text.lowercased()
            }
        }
        key.control = control
        key.command = command
        key.option = option
        key.shift = shift && key.special != nil
        return key
    }

    private static func baseKey(named name: String) -> IDEVimKey? {
        let lower = name.lowercased()
        switch lower {
        case "esc": return .escape
        case "cr", "enter", "return": return .enter
        case "bs": return .backspace
        case "del": return .special(.delete)
        case "tab": return .special(.tab)
        case "left": return .special(.left)
        case "right": return .special(.right)
        case "up": return .special(.up)
        case "down": return .special(.down)
        case "home": return .special(.home)
        case "end": return .special(.end)
        case "pageup": return .special(.pageUp)
        case "pagedown": return .special(.pageDown)
        case "lt": return .char("<")
        case "space": return .char(" ")
        case "bar": return .char("|")
        case "bslash": return .char("\\")
        default:
            if lower.hasPrefix("f"), let number = Int(lower.dropFirst()), (1...12).contains(number) {
                return .special(Special.functionKeys[number - 1])
            }
            if name.count == 1 {
                return .char(name.first!)
            }
            return nil
        }
    }

    /// Writes keys back in Vim's notation, the inverse of ``parse(_:)``.
    static func notation(_ keys: [IDEVimKey]) -> String {
        keys.map(\.description).joined()
    }
}
