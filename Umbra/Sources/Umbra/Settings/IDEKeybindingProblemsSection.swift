import AppKit
import Penumbra
import SwiftUI

/// Settings > Editor > Custom Keybindings: whether `keybindings.json` loaded, and what was skipped and why.
struct IDEKeybindingProblemsSection: View {
    let preset: Keymap
    @State private var report = IDEKeybindingFile.Report(fileExists: false, lines: [])

    var body: some View {
        IDESettingsSection(
            "Custom Keybindings",
            footer: "keybindings.json changes single shortcuts on top of the keymap. It is a list of entries such as " +
                "{ \"key\": \"cmd+shift+y\", \"command\": \"menu.findInFiles\" }; the command \"-\" removes a key. " +
                "An entry that is not valid is skipped and listed here. Reload applies your changes to open windows."
        ) {
            if !report.fileExists {
                Text("No custom keybindings. Every shortcut comes from the keymap above.")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } else if report.isClean {
                Text("keybindings.json loaded with no problems.")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } else {
                ForEach(Array(report.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .foregroundStyle(IDEAppearance.ColorToken.error)
                        .textSelection(.enabled)
                }
            }
            HStack {
                Button(report.fileExists ? "Open File" : "Create File") {
                    if let url = IDEKeybindingFile.createIfMissing() { NSWorkspace.shared.open(url) }
                    reload()
                }
                Button("Reload") {
                    reload()
                    IDEKeybindingFile.reloadOpenEditors()
                }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        report = IDEKeybindingFile.check(against: preset)
    }
}
