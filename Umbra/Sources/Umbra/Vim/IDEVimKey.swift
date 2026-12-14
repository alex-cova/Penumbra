import Foundation

// Vim mode's model has no AppKit in it: keys come in as `IDEVimKey`, the text is reached through
// `IDEVimBuffer`, and `IDEVimEngine` decides what each key does. `IDEVimController` is the only
// part that knows about `TextView` and `NSEvent`.

/// One key as Vim mode sees it: a typed character, a special key, or a Control chord.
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
    }

    /// The text the key types (one character), or "" for a special key.
    var text: String
    var special: Special?
    /// Control was held: `text` is then the lowercased letter (or `[`) the chord was made with.
    var control: Bool

    init(text: String, special: Special? = nil, control: Bool = false) {
        self.text = text
        self.special = special
        self.control = control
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

    /// The plain character this key types, if it types exactly one and is not a Control chord.
    var character: Character? {
        guard special == nil, !control, text.count == 1 else { return nil }
        return text.first
    }

    /// Escape, or one of the chords Vim treats as Escape (⌃[ and ⌃C).
    var isEscape: Bool {
        special == .escape || (control && (text == "[" || text == "c"))
    }

    var isDigit: Bool {
        guard let character, character.isASCII else { return false }
        return character.isNumber
    }

    /// Vim's notation: `x`, `<Esc>`, `<C-r>`, `<lt>` for a literal `<`.
    var description: String {
        if let special { return "<\(special.rawValue)>" }
        if control { return "<C-\(text)>" }
        if text == "<" { return "<lt>" }
        return text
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

    /// The key a `<…>` name stands for (`Esc`, `CR`, `C-r`, `Space`, `Bar`), or nil.
    static func key(named name: String) -> IDEVimKey? {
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
            if lower.hasPrefix("c-"), name.count == 3, let letter = name.last {
                return .ctrl(letter)
            }
            return nil
        }
    }

    /// Writes keys back in Vim's notation, the inverse of ``parse(_:)``.
    static func notation(_ keys: [IDEVimKey]) -> String {
        keys.map(\.description).joined()
    }
}
