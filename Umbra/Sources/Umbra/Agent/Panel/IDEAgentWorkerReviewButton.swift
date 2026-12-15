import SwiftUI

struct IDEAgentWorkerReviewButton: View {
    let agent: IDEAgentController
    let chat: IDEAgentConversation
    @State private var presented = false

    var body: some View {
        if let branch = chat.delegation?.branch, let base = chat.delegation?.revision,
           let checkout = chat.rootOverride, let project = agent.projectRoot, let host = agent.host {
            Button("Review…", systemImage: "arrow.triangle.branch") { presented = true }
                .help("Review changes on " + branch)
                .disabled(chat.isRunning || chat.jobs.hasRunning)
                .sheet(isPresented: $presented) {
                    IDEAgentWorkerReviewSheet(agent: agent, chat: chat, review: IDEAgentWorkerReview(
                        project: project, checkout: checkout, branch: branch, base: base,
                        store: agent.worktreeStore, runner: host.agentGitRunner()))
                }
        }
    }
}
