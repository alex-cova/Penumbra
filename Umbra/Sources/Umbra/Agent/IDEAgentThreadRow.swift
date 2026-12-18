import SwiftUI

/// The live row shared by Code and the docked agent panel.
struct IDEAgentThreadRow: View {
    let agent: IDEAgentController
    let conversation: IDEAgentConversation
    let rename: () -> Void

    private var status: IDEAISidebarRow.Status {
        if conversation.isAwaitingUser { return .waiting }
        if conversation.isRunning || conversation.changingWorktree { return .running }
        if conversation.worktreeSetupFailed || conversation.hasFailedRun { return .failed }
        if conversation.isUnread { return .unread }
        return .none
    }

    private var detail: String {
        if conversation.worktreeSetupFailed { return "Worktree unavailable" }
        let choice = conversation.effectiveChoice
        let provider = agent.settings.acpAgent(for: choice)?.displayName
            ?? (choice.acpAgentID == nil ? choice.model : "ACP")
        let folder = conversation.rootOverride?.lastPathComponent ?? "Current checkout"
        return provider + " · " + (conversation.changingWorktree ? "Preparing…" : folder)
    }

    var body: some View {
        let receipt = conversation.receiptID
        let tab = conversation.id
        let savedID = conversation.conversationID
        HStack(spacing: 2) {
            IDEAISidebarRow(
                title: conversation.title, isSelected: tab == agent.selectedID,
                subtitle: conversation.pendingLoadID == nil ? detail : nil, status: status,
                action: { agent.select(tab) })
            if conversation.isRunning {
                IDEIconButton(systemImage: "stop.fill", help: "Stop “\(conversation.title)”") {
                    agent.stopThread(tab: tab, receipt: receipt)
                }
                .ideIconButtonSize(.compact)
            }
        }
        .contextMenu {
            Button("Rename…", action: rename)
            if conversation.isRunning {
                Button("Stop") { agent.stopThread(tab: tab, receipt: receipt) }
            } else {
                Button("Archive") { agent.setArchived(true, id: savedID) }
                    .disabled(!agent.canArchive(conversation))
                Button("Close") { agent.close(tab) }
                    .disabled(conversation.changingWorktree)
            }
        }
    }
}
