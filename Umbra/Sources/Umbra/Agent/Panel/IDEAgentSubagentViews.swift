import AgentKit
import SwiftUI

/// The helper agents shown on one transcript row.
struct IDEAgentSubagentStrips: View {
    let ids: [String]
    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.pinnedConversation) private var pinned

    var body: some View {
        let conversation = workspace.agent.shown(pinned)
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            ForEach(ids, id: \.self) { id in
                if let child = conversation.subagents[id] {
                    IDEAgentSubagentStrip(child: child, conversation: conversation)
                }
            }
        }
    }
}

/// One helper agent: who it is, how it is doing, and, for an external one, what it is asking. A native
/// child's cards are on the call's card itself.
private struct IDEAgentSubagentStrip: View {
    let child: IDEAgentSubagent
    let conversation: IDEAgentConversation

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Button {
                    conversation.openSubagentID = child.id
                } label: {
                    HStack(spacing: IDEAppearance.Spacing.sm) {
                        Image(systemName: "person.2").frame(width: 16).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(child.title).font(IDEAppearance.Typography.sectionHeader).lineLimit(1)
                            HStack(spacing: IDEAppearance.Spacing.xs) {
                                IDEAgentSubagentStatus(child: child)
                                if !child.lastUpdate.isEmpty {
                                    Text("· \(child.lastUpdate)").lineLimit(1).truncationMode(.tail)
                                }
                            }
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show what \(child.title) did")
                if child.isExternal, conversation.canStopSubagent(child) {
                    Button("Stop") { conversation.stopSubagent(id: child.id) }
                        .controlSize(.small)
                        .accessibilityLabel("Stop \(child.title)")
                        .help("Stop this subagent and leave the others going")
                }
            }
            .padding(IDEAppearance.Spacing.sm)

            if child.isExternal {
                IDEAgentSubagentCards(children: conversation.subagents.subtree(of: child.id), conversation: conversation)
            }
        }
        .background(IDEAppearance.ColorToken.card.opacity(IDEAppearance.Opacity.dimmed))
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
    }
}

/// The open cards of a child and of the children below it, so none waits out of sight.
private struct IDEAgentSubagentCards: View {
    let children: [IDEAgentSubagent]
    let conversation: IDEAgentConversation
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        ForEach(children) { child in
            ForEach(child.waiting) { entry in
                if let request = entry.approval {
                    Divider().overlay(IDEAppearance.ColorToken.border)
                    IDEAgentApprovalView(
                        request: request,
                        decide: { conversation.decide(callID: request.callID, child: child.id, $0) },
                        approveWith: { conversation.approve(callID: request.callID, child: child.id, shortcut: $0) },
                        onCopyFailed: { workspace.agent.showToast(.copyFailed($0)) })
                }
            }
        }
    }
}

/// "Working · 12 sec", "Finished · 1 min, 4 sec". A running child's time counts up by itself.
struct IDEAgentSubagentStatus: View {
    let child: IDEAgentSubagent

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Text(child.stateText)
                .foregroundStyle(child.state == .failed ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
            if let started = child.startedAt {
                if child.isLive {
                    Text("·")
                    Text(started, style: .relative).monospacedDigit()
                } else if let finished = child.finishedAt {
                    Text("· \(Self.duration(from: started, to: finished))")
                }
            }
        }
    }

    static func duration(from start: Date, to end: Date) -> String {
        Duration.seconds(max(0, end.timeIntervalSince(start)))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

/// One helper agent's own page: where it sits, what it was asked, what it ran and changed, and what it said.
struct IDEAgentSubagentView: View {
    let child: IDEAgentSubagent
    let conversation: IDEAgentConversation
    @Environment(IDEWorkspace.self) private var workspace
    @State private var showsTask = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(IDEAppearance.ColorToken.border)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
                    if !child.task.isEmpty { task }
                    if let problem = child.problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.error)
                            .textSelection(.enabled)
                    }
                    if !commands.isEmpty { commandList }
                    if !child.changedFiles.isEmpty { files }
                    heading("Transcript")
                    if child.entries.isEmpty {
                        Text(child.isLive ? "Nothing yet." : "Nothing was recorded.")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                    ForEach(child.entries) { entry in
                        IDEAgentEntryView(entry: entry)
                    }
                }
                .padding(IDEAppearance.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
        }
    }

    private var commands: [IDEAgentCommandItem] { IDEAgentCommandLog.items(child.entries) }

    private var header: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    crumb("Chat") { conversation.openSubagentID = nil }
                    ForEach(conversation.subagents.path(to: child.id)) { step in
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                        if step.id == child.id {
                            Text(step.title).lineLimit(1)
                        } else {
                            crumb(step.title) { conversation.openSubagentID = step.id }
                        }
                    }
                }
                .font(IDEAppearance.Typography.caption)
            }
            HStack(spacing: IDEAppearance.Spacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(child.title).font(IDEAppearance.Typography.sectionHeader).lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: IDEAppearance.Spacing.xs) {
                        IDEAgentSubagentStatus(child: child)
                        Text("· Started by \(parentName)")
                        if let updated = child.updatedAt {
                            Text("· Updated \(updated.formatted(date: .omitted, time: .standard))")
                        }
                    }
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                if conversation.canStopSubagent(child) {
                    Button("Stop") { conversation.stopSubagent(id: child.id) }
                        .controlSize(.small)
                        .accessibilityLabel("Stop \(child.title)")
                        .help("Stop this subagent and leave the others going")
                }
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.sm)
    }

    private var parentName: String {
        child.parentID.flatMap { conversation.subagents[$0]?.title } ?? "this chat"
    }

    private func crumb(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .foregroundStyle(IDEAppearance.ColorToken.accent)
            .lineLimit(1)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(IDEAppearance.Typography.sectionHeader)
            .accessibilityAddTraits(.isHeader)
    }

    private var task: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            heading("Task")
            Text(child.task)
                .font(IDEAppearance.Typography.caption)
                .lineLimit(showsTask ? nil : 4)
                .textSelection(.enabled)
            if child.task.count > 240 {
                Button(showsTask ? "Show Less" : "Show All") { showsTask.toggle() }
                    .buttonStyle(.plain)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.accent)
            }
        }
    }

    private var commandList: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            heading("Commands")
            ForEach(commands) { command in
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Image(systemName: command.isRunning ? "hourglass" : command.isError ? "xmark.circle.fill" : "checkmark.circle")
                        .foregroundStyle(command.isError ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                        .accessibilityLabel(command.isRunning ? "Running" : command.isError ? "Failed" : "Finished")
                    Text(command.line).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                .font(IDEAppearance.Typography.monoSmall)
            }
        }
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            heading("Files")
            ForEach(child.changedFiles, id: \.self) { path in
                Button {
                    Task { await workspace.agentEntry.openCitedFile(.init(path: path)) }
                } label: {
                    Text(path).font(IDEAppearance.Typography.monoSmall).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Open \(path)")
            }
        }
    }
}
