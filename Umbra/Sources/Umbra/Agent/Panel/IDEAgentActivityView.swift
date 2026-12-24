import AgentKit
import SwiftUI

/// Work managed by this project window, including chats that are not selected.
struct IDEAgentActivityView: View {
    let agent: IDEAgentController
    let open: (IDEAgentConversation, UUID?) -> Void
    let openScheduled: (UUID) -> Void
    let openChanges: (IDEAgentConversation) -> Void
    var openSubagent: (IDEAgentConversation, String) -> Void = { _, _ in }

    private struct RecentActivity: Identifiable {
        /// The same on every evaluation: a fresh id would replace the row each time the agent writes.
        let id: String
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
            return RecentActivity(
                id: run.id.uuidString, date: run.endedAt ?? run.startedAt, title: run.scheduleName,
                detail: "Schedule · \(run.outcome ?? "No outcome recorded")", symbol: "calendar"
            ) { openScheduled(run.conversationID) }
        }
        for conversation in agent.conversations {
            if !scheduledIDs.contains(conversation.conversationID) {
                items += conversation.recentRuns.filter { $0.conversationID == conversation.conversationID }.map { run in
                    RecentActivity(id: run.id.uuidString, date: run.finishedAt, title: run.title,
                                   detail: "\(run.provider) · \(run.outcome)", symbol: "clock") { open(conversation, run.promptID) }
                }
            }
            items += conversation.subagents.all.compactMap { child in
                guard !child.isLive, let date = child.finishedAt else {
                    return nil
                }
                return RecentActivity(
                    id: "\(conversation.id)/\(child.id)", date: date, title: child.title,
                    detail: "Subagent · \(child.stateText) · \(conversation.title)",
                    symbol: "person.2"
                ) { openSubagent(conversation, child.id) }
            }
            // A command no card shows (run again, or a terminal the agent never reported) is listed by its job.
            items += conversation.commandItems.filter { !$0.isInTranscript && !$0.isRunning }.compactMap { command in
                guard let date = command.finishedAt else {
                    return nil
                }
                return RecentActivity(id: command.id.description, date: date, title: command.line,
                                      detail: "Command · \(command.note ?? "Finished") · \(conversation.title)",
                                      symbol: "terminal") { open(conversation, nil) }
            }
            items += conversation.entries.suffix(60).compactMap { entry -> RecentActivity? in
                guard let date = entry.toolFinishedAt else {
                    return nil
                }
                if entry.kind == .notice {
                    return RecentActivity(id: entry.id.uuidString, date: date, title: entry.text, detail: conversation.title,
                                          symbol: "person.2") { open(conversation, entry.id) }
                }
                guard case .toolCall(let name) = entry.kind, let result = entry.output else {
                    return nil
                }
                let outcome = result.isError ? "Failed" : "Finished"
                if let command = IDEAgentCommandLog.commandLine(name: name, arguments: entry.text) {
                    // Left running after its call finished: it is under Active.
                    guard !conversation.jobs.running.contains(where: { $0.callID != nil && $0.callID == entry.callID })
                    else { return nil }
                    return RecentActivity(id: entry.id.uuidString, date: date, title: command,
                                          detail: "Command · \(outcome) · \(conversation.title)", symbol: "terminal") { open(conversation, entry.id) }
                }
                // A call whose child has a record is listed through the record below.
                guard name == "task" || name == "explore", entry.subagentIDs.isEmpty,
                      (try? JSONValue(parsing: entry.text))?["background"]?.boolValue != true else { return nil }
                return RecentActivity(id: entry.id.uuidString, date: date, title: IDEAgentToolSummary.title(name: name, arguments: entry.text),
                                      detail: "Subagent · \(outcome) · \(conversation.title)", symbol: "person.2") { open(conversation, entry.id) }
            }
        }
        return Array(items.sorted { $0.date > $1.date }.prefix(16))
    }

    var body: some View {
        // An external child can outlive the turn that started it.
        // So can a command.
        let active = agent.conversations.filter { $0.isRunning || !$0.subagents.live.isEmpty || $0.jobs.hasRunning }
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
                            ForEach(Self.liveRows(conversation.subagents), id: \.child.id) { row in
                                activityRow(
                                    title: row.child.title,
                                    detail: Self.detail(row.child, in: conversation.subagents),
                                    symbol: row.child.state == .waiting ? "exclamationmark.circle" : "person.2",
                                    date: row.child.startedAt,
                                    open: { openSubagent(conversation, row.child.id) },
                                    stop: conversation.canStopSubagent(row.child)
                                        ? { conversation.stopSubagent(id: row.child.id) } : nil)
                                    .padding(.leading, IDEAppearance.Spacing.md * CGFloat(row.depth + 1))
                            }
                            ForEach(conversation.commandItems.filter(\.isRunning)) { command in
                                activityRow(title: command.line, detail: command.note ?? "Command", symbol: "terminal",
                                            date: command.startedAt,
                                            open: { open(conversation, command.isInTranscript ? command.id : nil) },
                                            stop: stopAction(command, in: conversation))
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

    private func stopAction(_ command: IDEAgentCommandItem, in conversation: IDEAgentConversation) -> (() -> Void)? {
        if let job = command.jobID, command.canStop {
            return { conversation.jobs.stop(job) }
        }
        guard conversation.canStopCommand(entryID: command.id) else {
            return nil
        }
        return { conversation.stopCommand(entryID: command.id) }
    }

    /// The children still going, each under its parent. A finished parent keeps its place while one of
    /// its own is running.
    static func liveRows(_ subagents: IDEAgentSubagents) -> [(child: IDEAgentSubagent, depth: Int)] {
        subagents.all.filter { child in subagents.subtree(of: child.id).contains(where: \.isLive) }
            .map { (child: $0, depth: subagents.path(to: $0.id).count - 1) }
    }

    static func detail(_ child: IDEAgentSubagent, in subagents: IDEAgentSubagents) -> String {
        let parent = child.parentID.flatMap { subagents[$0]?.title }
        return [child.agent.isEmpty ? nil : child.agent, parent.map { "Subagent of \($0)" } ?? "Subagent",
                child.stateText, child.lastUpdate.isEmpty ? nil : child.lastUpdate]
            .compactMap(\.self).joined(separator: " · ")
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(IDEAppearance.Typography.sectionHeader)
            .accessibilityAddTraits(.isHeader)
            .padding(IDEAppearance.Spacing.sm)
    }

    private func runRow(_ conversation: IDEAgentConversation) -> some View {
        // A chat whose turn has ended is listed only for the children it left running; its Stop ends them all.
        let idle = conversation.isRunning ? "Running" : conversation.subagents.live.isEmpty ? "Commands running" : "Subagents working"
        let state = conversation.isAwaitingUser ? "Waiting for you" : conversation.status ?? idle
        let hasChanges = !conversation.liveChanges.isEmpty || conversation.transcriptChanges.cards.contains { !$0.isReverted }
        let scheduled = agent.scheduler.runs.contains { $0.conversationID == conversation.conversationID }
        return activityRow(
            title: conversation.title,
            detail: "\(conversation.activityProvider) · \(state)",
            symbol: conversation.isAwaitingUser ? "exclamationmark.circle" : scheduled ? "calendar" : "hourglass",
            date: conversation.isRunning ? conversation.runStartedAt : nil,
            open: { open(conversation, conversation.pendingDecision?.id) },
            changes: hasChanges ? { openChanges(conversation) } : nil,
            stop: conversation.isRunning || !conversation.lingeringSubagents.isEmpty ? { conversation.stop() } : nil)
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
