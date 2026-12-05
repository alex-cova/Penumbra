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
            footer: "Entries in keybindings.json that are invalid are skipped; the preset's binding stays. Reload after editing the file; open windows pick up new bindings the next time the keymap is applied."
        ) {
            if !report.fileExists {
                Text("No keybindings.json yet.")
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
                Button("Reload") { reload() }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        report = IDEKeybindingFile.check(against: preset)
    }
}
