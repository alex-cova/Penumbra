import AppKit
import Penumbra
import SwiftUI

/// The Help menu. Find Action… is the command palette, which used to sit in Navigate; it keeps the
/// preset's key.
struct IDEHelpMenu: View {
    let ref: IDEWorkspaceRef?

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref?.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Button("Command Palette…", systemImage: "command", action: { workspace?.palette.showCommandPalette() })
            .menuShortcut(.commandPalette, in: preset)
            .disabled(workspace == nil)
        Divider()
        Button("Welcome Tour") { workspace?.showFirstRunGuide() }
            .disabled(workspace == nil)
        Divider()
        Button("Umbra on GitHub") {
            if let url = URL(string: "https://github.com/alex-cova/Penumbra") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
