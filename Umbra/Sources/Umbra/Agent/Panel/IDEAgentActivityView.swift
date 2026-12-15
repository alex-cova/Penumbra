import AgentKit
import SwiftUI

/// Work managed by this project window, including chats that are not selected.
struct IDEAgentActivityView: View {
    let agent: IDEAgentController
    let open: (IDEAgentConversation, UUID?) -> Void
    let openScheduled: (UUID) -> Void
    let openChanges: (IDEAgentConversation) -> Void

    private struct RecentActivity: Identifiable {
        let id: UUID
        let date: Date
        let title: String
        let detail: String
        let symbol: String
        let open: () -> Void
    }

    private var recent: [RecentActivity] {
        let scheduledIDs = Set(agent.scheduler.runs.map(\.conversationID))
        var items = agent.scheduler.runs.prefix(12).compactMap { run -> RecentActivity? in
            if run.endedAt == nil, agent.conversations.contains(where: { $0.conversationID == run.conversationID && $0.isRunning }) {
                return nil
            }
            return RecentActivity(id: run.id, date: run.endedAt ?? run.startedAt, title: run.scheduleName,
                                  detail: "Schedule · \(run.outcome ?? "No outcome recorded")", symbol: "calendar",
                                  open: { openScheduled(run.conversationID) })
        }
        for conversation in agent.conversations {
            if !scheduledIDs.contains(conversation.conversationID) {
                items += conversation.recentRuns.filter { $0.conversationID == conversation.conversationID }.map { run in
                    RecentActivity(id: run.id, date: run.finishedAt, title: run.title,
                                   detail: "\(run.provider) · \(run.outcome)", symbol: "clock",
                                   open: { open(conversation, run.promptID) })
                }
            }
            items += conversation.entries.suffix(60).compactMap { entry -> RecentActivity? in
                guard let date = entry.toolFinishedAt else { return nil }
                if entry.kind == .notice {
                    return RecentActivity(id: entry.id, date: date, title: entry.text, detail: conversation.title,
                                          symbol: "person.2", open: { open(conversation, entry.id) })
                }
                guard case .toolCall(let name) = entry.kind, let result = entry.output else { return nil }
                let outcome = result.isError ? "Failed" : "Finished"
                if let command = IDEAgentCommandLog.commandLine(name: name, arguments: entry.text) {
                    return RecentActivity(id: entry.id, date: date, title: command,
                                          detail: "Command · \(outcome) · \(conversation.title)", symbol: "terminal",
                                          open: { open(conversation, entry.id) })
                }
                guard name == "task" || name == "explore",
                      (try? JSONValue(parsing: entry.text))?["background"]?.boolValue != true else { return nil }
                return RecentActivity(id: entry.id, date: date, title: IDEAgentToolSummary.title(name: name, arguments: entry.text),
                                      detail: "Subagent · \(outcome) · \(conversation.title)", symbol: "person.2",
                                      open: { open(conversation, entry.id) })
            }
        }
        return Array(items.sorted { $0.date > $1.date }.prefix(16))
    }

    var body: some View {
        let active = agent.conversations.filter(\.isRunning)
        let recent = self.recent

        if active.isEmpty && recent.isEmpty {
            IDEAIInspectorEmptyState(symbol: "list.bullet.rectangle", title: "No activity yet",
                                     message: "Run an agent to see its work here.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !active.isEmpty {
                        heading("Active")
                        ForEach(active) { conversation in
                            runRow(conversation)
                            ForEach(conversation.runningChildren) { child in
                                let entry = conversation.entries.first {
                                    $0.callID.flatMap { conversation.runningChildCalls[$0] } == child.id
                                }
                                activityRow(title: child.description.isEmpty ? child.agent : child.description,
                                            detail: "\(child.agent) · Subagent", symbol: "person.2",
                                            open: { open(conversation, entry?.id) },
                                            stop: { conversation.stopSubagent(sessionID: child.id) })
                                    .padding(.leading, IDEAppearance.Spacing.md)
                            }
                            ForEach(IDEAgentCommandLog.items(conversation.entries).filter(\.isRunning)) { command in
                                activityRow(title: command.line, detail: "Command", symbol: "terminal",
                                            open: { open(conversation, command.id) },
                                            stop: conversation.canStopCommand(entryID: command.id)
                                                ? { conversation.stopCommand(entryID: command.id) } : nil)
                                    .padding(.leading, IDEAppearance.Spacing.md)
                            }
                            Divider()
                        }
                    }
                    if !recent.isEmpty {
                        heading("Recent")
                        ForEach(recent) { item in
                            activityRow(title: item.title, detail: item.detail, symbol: item.symbol,
                                        date: item.date, open: item.open, stop: nil)
                        }
                    }
                }
                .padding(IDEAppearance.Spacing.sm)
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(IDEAppearance.Typography.sectionHeader)
            .accessibilityAddTraits(.isHeader)
            .padding(IDEAppearance.Spacing.sm)
    }

    private func runRow(_ conversation: IDEAgentConversation) -> some View {
        let state = conversation.isAwaitingUser ? "Waiting for you" : conversation.status ?? "Running"
        let hasChanges = !conversation.liveChanges.isEmpty || conversation.entries.contains { $0.kind == .changes && !$0.isReverted }
        let scheduled = agent.scheduler.runs.contains { $0.conversationID == conversation.conversationID }
        return activityRow(
            title: conversation.title,
            detail: "\(conversation.activityProvider) · \(state)",
            symbol: conversation.isAwaitingUser ? "exclamationmark.circle" : scheduled ? "calendar" : "hourglass",
            date: conversation.runStartedAt, open: { open(conversation, conversation.pendingDecision?.id) },
            changes: hasChanges ? { openChanges(conversation) } : nil,
            stop: { conversation.stop() })
    }

    private func activityRow(title: String, detail: String, symbol: String, date: Date? = nil,
                             open: @escaping () -> Void, changes: (() -> Void)? = nil, stop: (() -> Void)?) -> some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Button(action: open) {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    Image(systemName: symbol).frame(width: 16).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(IDEAppearance.Typography.sectionHeader).lineLimit(1)
                        Text(detail).font(IDEAppearance.Typography.caption).lineLimit(1)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
            if let date {
                Text(date, style: .relative)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if let changes {
                IDEIconButton(systemImage: "plusminus.circle", help: "Show File Changes", action: changes)
            }
            if let stop {
                Button("Stop", action: stop)
                    .controlSize(.small)
                    .accessibilityLabel("Stop \(title)")
            }
        }
        .padding(IDEAppearance.Spacing.sm)
    }
}
