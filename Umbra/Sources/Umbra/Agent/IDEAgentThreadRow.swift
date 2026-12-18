import SwiftUI

/// The live row shared by Code and the docked agent panel.
struct IDEAgentThreadRow: View {
    let agent: IDEAgentController
    let conversation: IDEAgentConversation
    var remote: IDEAIThreadAddress?
    var isPresented = true
    let select: () -> Void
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
                title: conversation.title, isSelected: isPresented && (remote != nil || tab == agent.selectedID),
                subtitle: conversation.pendingLoadID == nil ? detail : nil, status: status,
                action: select)
            if conversation.isRunning {
                IDEIconButton(systemImage: "stop.fill", help: "Stop “\(conversation.title)”") {
                    agent.stopThread(tab: tab, receipt: receipt)
                }
                .ideIconButtonSize(.compact)
            }
        }
        .contextMenu {
            if let remote {
                Button("Show Project Window") { IDEAIProjectThreads.shared.focus(remote) }
            } else {
                Button("Rename…", action: rename)
            }
            if conversation.isRunning {
                Button("Stop") { agent.stopThread(tab: tab, receipt: receipt) }
            } else if remote == nil {
                Button("Archive") { agent.setArchived(true, id: savedID) }
                    .disabled(!agent.canArchive(conversation))
                Button("Close") { agent.close(tab) }
                    .disabled(conversation.changingWorktree)
            }
        }
    }
}
