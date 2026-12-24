import AppKit
import Penumbra
import SwiftUI

/// The keys as text, for the places that teach them: the welcome page, the tour, tooltips, empty
/// states and the command palette. Always read from here, never typed into a string: a key depends
/// on the keymap, the Go to File choice and `keybindings.json`.
extension IDEMenuShortcuts {
    /// `⇧⌘F`, or `nil` when `command` has no key right now.
    @MainActor
    static func displayString(for command: IDEMenuCommand, preferences: IDEPreferences = .shared) -> String? {
        displayString(
            for: command,
            in: preferences.keymapPreset,
            goToFile: preferences.goToFileShortcut,
            fileRevision: preferences.menuShortcutRevision
        )
    }

    static func displayString(
        for command: IDEMenuCommand,
        in preset: KeymapPreset,
        goToFile: GoToFileShortcut? = nil,
        fileRevision: Int = 0
    ) -> String? {
        if let shortcut = shortcut(for: command, in: preset, goToFile: goToFile, fileRevision: fileRevision) {
            return displayString(of: shortcut)
        }
        // Double-tap Shift is not a key equivalent, but it is what opens Go to File.
        if command == .goToFile, goToFile == .doubleShift, IDEKeybindingFile.menuOverride(for: command) == nil {
            return "⇧⇧"
        }
        return nil
    }

    /// A menu shortcut in the notation menus use, with names for the keys that have no character.
    static func displayString(of shortcut: KeyboardShortcut) -> String {
        chord(of: shortcut).displayString
    }

    /// Next Problem is a menu key in some keymaps and an editor key in the others.
    @MainActor
    static func nextProblemKey(preferences: IDEPreferences = .shared) -> String? {
        displayString(for: .nextProblem, preferences: preferences) ?? preferences.displayString(for: .goToNextProblem)
    }

    /// `text (key)`, or `text` alone when there is no key to show.
    static func label(_ text: String, key: String?) -> String {
        key.map { "\(text) (\($0))" } ?? text
    }

    private static func chord(of shortcut: KeyboardShortcut) -> KeyChord {
        var modifiers: KeyChord.Modifiers = []
        if shortcut.modifiers.contains(.command) { modifiers.insert(.command) }
        if shortcut.modifiers.contains(.option) { modifiers.insert(.option) }
        if shortcut.modifiers.contains(.control) { modifiers.insert(.control) }
        if shortcut.modifiers.contains(.shift) { modifiers.insert(.shift) }
        let character = shortcut.key.character
        guard let name = keyName(of: character), let named = KeyChord(binding: name) else {
            return KeyChord(String(character), modifiers)
        }
        return KeyChord(key: named.key, modifiers: modifiers)
    }

    /// The name `KeyChord(binding:)` knows a non-character key by.
    private static func keyName(of character: Character) -> String? {
    // swiftlint:disable:previous cyclomatic_complexity
        switch character {
        case KeyEquivalent.return.character:
            return "return"
        case KeyEquivalent.tab.character:
            return "tab"
        case KeyEquivalent.space.character:
            return "space"
        case KeyEquivalent.escape.character:
            return "escape"
        case KeyEquivalent.delete.character:
            return "delete"
        case KeyEquivalent.deleteForward.character:
            return "forwarddelete"
        case KeyEquivalent.upArrow.character:
            return "up"
        case KeyEquivalent.downArrow.character:
            return "down"
        case KeyEquivalent.leftArrow.character:
            return "left"
        case KeyEquivalent.rightArrow.character:
            return "right"
        case KeyEquivalent.home.character:
            return "home"
        case KeyEquivalent.end.character:
            return "end"
        case KeyEquivalent.pageUp.character:
            return "pageup"
        case KeyEquivalent.pageDown.character:
            return "pagedown"
        default:
            guard let scalar = character.unicodeScalars.first else {
                return nil
            }
            let number = Int(scalar.value) - NSF1FunctionKey + 1
            return (1 ... 12).contains(number) ? "f\(number)" : nil
        }
    }
}

extension IDEPreferences {
    /// The key that runs an editor action in the current keymap, or `nil` when it has none.
    func displayString(for action: EditorActionID) -> String? {
        keymap.stroke(for: action)?.displayString
    }
}

extension EditorCommand {
    /// A palette row for something that is also a menu item: it shows the item's current key.
    init(
        id: String,
        title: String,
        group: String,
        menu command: IDEMenuCommand,
        aliases: [String] = [],
        action: @escaping @MainActor @Sendable () -> Void
    ) {
        self.init(
            id: id,
            title: title,
            group: group,
            aliases: aliases,
            currentShortcut: { IDEMenuShortcuts.displayString(for: command) },
            action: action
        )
    }
}
