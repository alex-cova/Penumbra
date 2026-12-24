@preconcurrency import AppKit

/// A single key press: a key token plus the modifier keys held with it.
///
/// The key is stored either as a lowercased character (matched against
/// `NSEvent.charactersIgnoringModifiers`) or as a hardware key code — the latter for keys
/// that produce no stable character, such as the arrows, Escape, Tab and Return.
public struct KeyChord: Hashable, Sendable {
    /// Modifier keys, restricted to the four that matter for editor shortcuts.
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }

        public static let command = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let control = Modifiers(rawValue: 1 << 2)
        public static let shift = Modifiers(rawValue: 1 << 3)

        /// Narrows raw AppKit flags down to the four editor modifiers.
        public init(_ flags: NSEvent.ModifierFlags) {
            var result: Modifiers = []
            let masked = flags.intersection(.deviceIndependentFlagsMask)
            if masked.contains(.command) { result.insert(.command) }
            if masked.contains(.option) { result.insert(.option) }
            if masked.contains(.control) { result.insert(.control) }
            if masked.contains(.shift) { result.insert(.shift) }
            self = result
        }

        /// Canonical macOS ordering: Control, Option, Shift, Command.
        public var displayString: String {
            var result = ""
            if contains(.control) { result += "\u{2303}" }
            if contains(.option) { result += "\u{2325}" }
            if contains(.shift) { result += "\u{21E7}" }
            if contains(.command) { result += "\u{2318}" }
            return result
        }
    }

    public enum Key: Hashable, Sendable {
        case character(String)
        case code(UInt16)
    }

    public let key: Key
    public let modifiers: Modifiers

    public init(key: Key, modifiers: Modifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }

    /// `"cmd+shift+k"`, `"ctrl+space"`, `"opt+up"`. Unknown names fail.
    public init?(binding: String) {
        let parts = binding.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let keyName = parts.last, !keyName.isEmpty else { return nil }
        var modifiers: Modifiers = []
        for part in parts.dropLast() {
            switch part {
            case "cmd", "command", "⌘":
                modifiers.insert(.command)
            case "opt", "option", "alt", "⌥":
                modifiers.insert(.option)
            case "ctrl", "control", "⌃":
                modifiers.insert(.control)
            case "shift", "⇧":
                modifiers.insert(.shift)
            default:
                return nil
            }
        }
        if let code = Self.keyCode(named: keyName) {
            self.init(code: code, modifiers)
        } else if keyName.count == 1 {
            self.init(keyName, modifiers)
        } else {
            return nil
        }
    }

    /// The hardware codes of F1 to F12, in order.
    private static let functionKeyCodes: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]

    /// Hardware codes for keys that `KeyChord(event:)` matches by code rather than by character.
    private static func keyCode(named name: String) -> UInt16? {
        switch name {
        case "space": return 0x31
        case "return", "enter": return 0x24
        case "tab": return 0x30
        case "escape", "esc": return 0x35
        case "delete", "backspace": return 0x33
        case "forwarddelete": return 0x75
        case "up": return 0x7E
        case "down": return 0x7D
        case "left": return 0x7B
        case "right": return 0x7C
        case "home": return 0x73
        case "end": return 0x77
        case "pageup": return 0x74
        case "pagedown": return 0x79
        default:
            if name.hasPrefix("f"), let number = Int(name.dropFirst()), (1 ... 12).contains(number) {
                return functionKeyCodes[number - 1]
            }
            return nil
        }
    }

    /// Character-keyed chord, e.g. `KeyChord("a", [.command, .shift])` for ⌘⇧A.
    public init(_ character: String, _ modifiers: Modifiers = []) {
        self.key = .character(character.lowercased())
        self.modifiers = modifiers
    }

    /// Key-code-keyed chord, e.g. `KeyChord(code: 0x7E, [.option])` for ⌥↑.
    public init(code: UInt16, _ modifiers: Modifiers = []) {
        self.key = .code(code)
        self.modifiers = modifiers
    }

    /// The chord an event represents, using its character when one is available and falling
    /// back to the key code otherwise. `characterKeys` lists the codes that should still be
    /// matched by character even though AppKit also reports a usable character for them.
    public init(event: NSEvent) {
        self.modifiers = Modifiers(event.modifierFlags)
        if let characters = event.charactersIgnoringModifiers?.lowercased(),
           characters.count == 1,
           let scalar = characters.unicodeScalars.first,
           !CharacterSet.controlCharacters.contains(scalar),
           // AppKit reports arrows / F-keys / Home / End as code points in the
           // private-use function-key block; those are matched by key code instead.
           !(0xF700...0xF8FF).contains(scalar.value),
           scalar != " " {
            self.key = .character(characters)
        } else {
            self.key = .code(event.keyCode)
        }
    }

    /// Every chord a binding may use for this key press, the most specific first.
    ///
    /// `charactersIgnoringModifiers` still applies Shift, so ⇧⌘- arrives as `_` and ⇧⌘8 as `*`, and
    /// the bracket keys arrive as characters although the presets bind them by position. A press
    /// with ⌘, ⌃ or ⌥ therefore also stands for its unshifted character and for its key code.
    static func candidates(for event: NSEvent) -> [KeyChord] {
        let chord = KeyChord(event: event)
        guard case .character(let character) = chord.key,
              !chord.modifiers.isDisjoint(with: [.command, .control, .option]) else { return [chord] }
        let isShiftedSymbol = chord.modifiers.contains(.shift) && character.first?.isLetter == false
        return candidates(for: chord, keyCode: event.keyCode,
                          unshifted: isShiftedSymbol ? event.characters(byApplyingModifiers: []) : nil)
    }

    static func candidates(for chord: KeyChord, keyCode: UInt16, unshifted: String?) -> [KeyChord] {
        var result = [chord]
        if let unshifted, unshifted.count == 1 {
            let alternative = KeyChord(unshifted, chord.modifiers)
            if alternative != chord { result.append(alternative) }
        }
        result.append(KeyChord(code: keyCode, chord.modifiers))
        return result
    }

    public var displayString: String {
        modifiers.displayString + Self.keyDisplayString(key)
    }

    private static func keyDisplayString(_ key: Key) -> String {
        switch key {
        case .character(let value):
            return value.uppercased()
        case .code(let code):
            switch code {
            case 0x7B: return "\u{2190}"
            case 0x7C: return "\u{2192}"
            case 0x7D: return "\u{2193}"
            case 0x7E: return "\u{2191}"
            case 0x24: return "\u{21A9}"
            case 0x30: return "\u{21E5}"
            case 0x35: return "\u{238B}"
            case 0x33: return "\u{232B}"
            case 0x75: return "\u{2326}"
            case 0x31: return "Space"
            case 0x73: return "\u{2196}"
            case 0x77: return "\u{2198}"
            case 0x74: return "\u{21DE}"
            case 0x79: return "\u{21DF}"
            case 0x4C: return "\u{2324}"
            case 0x21: return "["
            case 0x1E: return "]"
            default:
                if let index = functionKeyCodes.firstIndex(of: code) { return "F\(index + 1)" }
                return "#\(code)"
            }
        }
    }
}
