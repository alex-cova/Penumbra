import Foundation
import Penumbra

/// Bindings in `~/Library/Application Support/Umbra/keybindings.json`, applied after the chosen
/// preset. Each entry is `{ "key": "cmd+shift+k", "command": "toggleFindPanel" }`. A command of
/// `"-"` removes that key. A missing file leaves the preset unchanged.
enum IDEKeybindingFile {
    private struct Entry: Decodable {
        var key: String
        var command: String
    }

    static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Umbra/keybindings.json")
    }

    static func apply(to map: inout Keymap) {
        guard let url, let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return
        }
        for entry in entries {
            guard let stroke = KeyStroke(binding: entry.key) else { continue }
            if entry.command == "-" {
                map.unbind(stroke)
            } else {
                map.bind(stroke, to: EditorActionID(entry.command))
            }
        }
    }
}
