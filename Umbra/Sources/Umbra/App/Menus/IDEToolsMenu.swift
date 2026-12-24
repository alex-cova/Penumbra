import AppKit
import Penumbra
import SwiftUI

/// The Tools menu: the agent's chats, then what the languages contribute (HTTP, Database, diagrams).
struct IDEToolsMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Button("New Agent Chat", systemImage: "plus.bubble", action: { workspace?.agentEntry.newChat() })
            .menuShortcut(.newAgentChat, in: preset)
            .disabled(!(workspace?.hasOpenProject ?? false))
        Button("Next Agent Chat", action: { workspace?.agentEntry.selectChat(1) })
            .menuShortcut(.nextAgentChat, in: preset)
            .disabled(!(workspace?.hasOpenProject ?? false) || (workspace?.agent.conversations.count ?? 0) < 2)
        Button("Previous Agent Chat", action: { workspace?.agentEntry.selectChat(-1) })
            .menuShortcut(.previousAgentChat, in: preset)
            .disabled(!(workspace?.hasOpenProject ?? false) || (workspace?.agent.conversations.count ?? 0) < 2)
        IDEMenuContributions(menu: .tools, ref: ref)
    }
}
