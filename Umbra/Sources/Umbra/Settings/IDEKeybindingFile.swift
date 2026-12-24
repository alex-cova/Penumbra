import Foundation
import OSLog
import Penumbra
import SwiftUI

/// Bindings in `~/Library/Application Support/Umbra/keybindings.json`, applied after the chosen
/// preset. Each entry is `{ "key": "cmd+shift+k", "command": "toggleFindPanel" }`. A command of
/// `"-"` removes that key. A command of `menu.find` (any ``IDEMenuCommand`` name) changes that
/// menu item's shortcut instead of the editor keymap; a key of `"-"` removes the menu shortcut.
/// A key the file binds is taken from any other menu item that has it in the preset.
/// A missing file leaves the preset unchanged.
enum IDEKeybindingFile {
    private struct Entry: Decodable {
        var key: String
        var command: String
    }

    static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Umbra/keybindings.json")
    }

    /// Problems found by the last `apply`, for a settings screen to show. Empty when the file is absent or clean.
    nonisolated(unsafe) private(set) static var lastIssues: [KeymapOverrideIssue] = []
    /// Menu commands named in the last `apply`, keyed by `menu.find`. An empty value removes the shortcut.
    nonisolated(unsafe) private(set) static var menuOverrides: [String: String] = [:]
    /// Keys the file gives to a menu item, or to an editor action that did not have them: no other menu
    /// item may keep one, because menus see a key before the editor does.
    nonisolated(unsafe) private(set) static var claimedMenuShortcuts: Set<KeyboardShortcut> = []
    /// Set when the file exists but is not a JSON array of `{ "key", "command" }` entries.
    nonisolated(unsafe) private(set) static var lastFileProblem: String?

    private static let log = Logger(subsystem: "com.umbra.editor", category: "keybindings")

    static func apply(to map: inout Keymap) {
        lastIssues = []
        lastFileProblem = nil
        guard let url, let data = try? Data(contentsOf: url) else {
            menuOverrides = [:]
            claimedMenuShortcuts = []
            return
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            menuOverrides = [:]
            claimedMenuShortcuts = []
            lastFileProblem = "keybindings.json is not a JSON array of { \"key\", \"command\" } entries; it was ignored."
            log.warning("\(lastFileProblem ?? "", privacy: .public)")
            return
        }
        apply(entries.map { ($0.key, $0.command) }, to: &map)
    }

    /// What Settings shows: nothing wrong, or one line per problem.
    struct Report: Equatable {
        var fileExists: Bool
        var lines: [String]
        var isClean: Bool { lines.isEmpty }
    }

    /// Reads the file again against `preset` and reports what is wrong with it, without changing any live keymap.
    static func check(against preset: Keymap) -> Report {
        var scratch = preset
        apply(to: &scratch)
        let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        return report(fileExists: exists, fileProblem: lastFileProblem, issues: lastIssues)
    }

    static func report(fileExists: Bool, fileProblem: String?, issues: [KeymapOverrideIssue]) -> Report {
        Report(fileExists: fileExists, lines: [fileProblem].compactMap { $0 } + issues.map(\.message))
    }

    /// Reads the file again and pushes the resulting keymap onto every open editor. Settings' Reload
    /// button calls this; editing the file does not reach an editor until something applies the keymap.
    @MainActor
    static func reloadOpenEditors() {
        // Reading the keymap applies the file, including when no editor is open yet.
        _ = IDEPreferences.shared.keymap
        let registry = IDEWindowRegistry.shared
        if let workspace = registry.activeWorkspace {
            registry.applyPreferencesToAllWindows(including: workspace)
        } else {
            for workspace in registry.workspaces {
                workspace.applyPreferencesToOwnHosts()
            }
        }
        IDEPreferences.shared.menuShortcutRevision += 1
    }

    /// Creates `keybindings.json` with an empty list when there is none, and returns its location.
    static func createIfMissing() -> URL? {
        guard let url else { return nil }
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("[\n]\n".utf8).write(to: url)
        }
        return url
    }

    /// The key the file assigned to `command`, or nil when the file left that menu item on the preset.
    static func menuOverride(for command: IDEMenuCommand) -> String? {
        menuOverrides[command.bindingID]
    }

    /// The same, for entries already read (tests, and a future settings editor).
    static func apply(_ entries: [(key: String, command: String)], to map: inout Keymap) {
        var menu: [String: String] = [:]
        var editor: [(key: String, command: String)] = []
        var issues: [KeymapOverrideIssue] = []
        var claimed: Set<KeyboardShortcut> = []
        for entry in entries {
            guard let command = IDEMenuCommand.command(bindingID: entry.command) else {
                editor.append(entry)
                continue
            }
            if entry.key == "-" {
                menu[command.bindingID] = ""
            } else if let stroke = KeyStroke(binding: entry.key), !stroke.isChorded,
                      let shortcut = IDEMenuShortcuts.keyboardShortcut(for: stroke.chords[0]) {
                menu[command.bindingID] = entry.key
                claimed.insert(shortcut)
            } else {
                issues.append(KeymapOverrideIssue(key: entry.key, command: entry.command, kind: .invalidKey))
            }
        }
        menuOverrides = menu
        let preset = map
        issues += map.applyOverrides(editor)
        for (stroke, action) in map.bindings where preset.action(for: stroke) != action {
            if let shortcut = IDEMenuShortcuts.keyboardShortcut(for: stroke.chords[0]) { claimed.insert(shortcut) }
        }
        claimedMenuShortcuts = claimed
        lastIssues = issues
        for issue in issues {
            log.warning("keybindings.json: \(issue.message, privacy: .public)")
        }
    }
}
