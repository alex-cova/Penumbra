import Foundation

public extension EditorActionID {
    /// Every action the editor itself defines.
    static var allBuiltIn: Set<EditorActionID> { Set(builtInTitles.keys) }
}

/// A problem found while applying user keybinding overrides. The entry is skipped; the preset's binding stays.
public struct KeymapOverrideIssue: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The key text is not a keystroke (`"cmd+shift+k"`, or two chords `"cmd+k cmd+d"`).
        case invalidKey
        /// The command is not a known action (a typo would otherwise leave the key bound to nothing).
        case unknownCommand
        /// `"-"` for a key that is not bound.
        case nothingToRemove
        /// A single chord that begins an existing two-chord binding would make that binding unreachable.
        case shadowsChordedBinding(EditorActionID)
        /// A two-chord stroke whose first chord is already a single-chord binding would never be reached.
        case firstChordIsBoundOnItsOwn(EditorActionID)
    }

    public let key: String
    public let command: String
    public let kind: Kind

    public init(key: String, command: String, kind: Kind) {
        self.key = key
        self.command = command
        self.kind = kind
    }

    public var message: String {
        switch kind {
        case .invalidKey: "\"\(key)\" is not a valid keystroke."
        case .unknownCommand: "\"\(command)\" is not a known command (for \"\(key)\")."
        case .nothingToRemove: "\"\(key)\" has no binding to remove."
        case .shadowsChordedBinding(let action): "\"\(key)\" would make the chord starting with it unreachable (\(action))."
        case .firstChordIsBoundOnItsOwn(let action): "The first chord of \"\(key)\" is already bound on its own to \(action)."
        }
    }
}

public extension Keymap {
    /// Applies `overrides` in order (`command` `"-"` removes the key). Entries that are invalid, name an unknown
    /// command, or would make another binding unreachable are skipped and reported; every other entry is applied.
    /// - Parameter knownActions: commands an entry may name; defaults to the editor's built-in actions.
    @discardableResult
    mutating func applyOverrides(_ overrides: [(key: String, command: String)],
                                 knownActions: Set<EditorActionID> = EditorActionID.allBuiltIn) -> [KeymapOverrideIssue] {
        var issues: [KeymapOverrideIssue] = []
        for entry in overrides {
            func report(_ kind: KeymapOverrideIssue.Kind) {
                issues.append(KeymapOverrideIssue(key: entry.key, command: entry.command, kind: kind))
            }
            guard let stroke = KeyStroke(binding: entry.key) else {
                report(.invalidKey)
                continue
            }
            if entry.command == "-" {
                // The presets bind the bracket keys by position; `keybindings.json` names them.
                let bound = [stroke, stroke.withBracketsByKeyCode].filter { self.action(for: $0) != nil }
                if bound.isEmpty { report(.nothingToRemove) } else { bound.forEach { unbind($0) } }
                continue
            }
            let action = EditorActionID(entry.command)
            guard knownActions.contains(action) else {
                report(.unknownCommand)
                continue
            }
            if !stroke.isChorded,
               let chorded = bindings.filter({ $0.key.prefix == stroke.chords[0] }).min(by: { $0.key.displayString < $1.key.displayString }) {
                report(.shadowsChordedBinding(chorded.value))
                continue
            }
            if stroke.isChorded, let single = self.action(for: KeyStroke(stroke.chords[0])) {
                report(.firstChordIsBoundOnItsOwn(single))
                continue
            }
            bind(stroke, to: action)
        }
        return issues
    }
}

private extension KeyStroke {
    /// The same stroke with `[` and `]` as the key codes the presets use for them.
    var withBracketsByKeyCode: KeyStroke {
        let chords = chords.map { chord in
            switch chord.key {
            case .character("["):
                KeyChord(code: 0x21, chord.modifiers)
            case .character("]"):
                KeyChord(code: 0x1E, chord.modifiers)
            default:
                chord
            }
        }
        return chords.count == 2 ? KeyStroke(chords[0], chords[1]) : KeyStroke(chords[0])
    }
}
