import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI
// swiftlint:disable file_length

/// "N files changed" for a run: each file opens in the diff viewer, and the whole run reverts.
struct IDEAgentChangesCard: View {
    let entry: IDEAgentEntry
    @Environment(IDEWorkspace.self) private var workspace
    /// Whether the file list is open. It repeats what Review changes shows, so it starts closed.
    @State private var showsFiles = false
    @State private var verification: IDEAgentRunVerification?
    @Environment(\.pinnedConversation) private var pinned

    private var agent: IDEAgentController { workspace.agent }
    private var chat: IDEAgentConversation { agent.shown(pinned) }
    private var count: Int { entry.fileChanges.count }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Label(
                "^[\(count) file](inflect: true) changed",
                systemImage: entry.isReverted ? "arrow.uturn.backward.circle" : "pencil.circle")
                .font(IDEAppearance.Typography.sectionHeader)
            if entry.isReverted {
                Text("Reverted").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
            } else if let verification {
                verificationLine(verification)
            }
            if !entry.isReverted {
                actions
            }
            DisclosureGroup(isExpanded: $showsFiles) {
                fileList
            } label: {
                Text("Files")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(IDEACPAccessibility.changes)
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .padding(IDEAppearance.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(IDEAppearance.ColorToken.card)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
        // Read once the card is there: the transcript streams, and the card must not follow it.
        .task(id: entry.id) { verification = chat.verification(forChangesCard: entry.id) }
    }

    private func verificationLine(_ verification: IDEAgentRunVerification) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(verification.summary, systemImage: verification.systemImage)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(verification.isFailure ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                .lineLimit(2)
            if let detail = verification.detail {
                Text(detail)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Review first, and the one action that undoes things last and apart from it.
    private var actions: some View {
        HStack {
            if !entry.isReviewOnly {
                Button("Review Changes") { workspace.agentEntry.reviewChanges(conversationID: chat.id) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("See a diff for each file this chat changed, and revert")
            } else {
                Text("Shared checkout").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            Spacer(minLength: IDEAppearance.Spacing.sm)
            if !entry.isReviewOnly {
                Button(role: .destructive) { chat.revert(entryID: entry.id) } label: {
                    Text("Revert Run (\(count) \(count == 1 ? "file" : "files"))")
                }
                .controlSize(.small)
                .disabled(chat.isRunning)
                .help("Restore every file this run changed; files you edited afterwards are left alone")
            }
        }
    }

    private var fileList: some View {
        let conflictPaths = Set(entry.conflicts.map(\.path))
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(entry.fileChanges) { change in
                let isConflict = conflictPaths.contains(change.path)
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Button {
                        chat.showDiff(for: change)
                    } label: {
                        HStack(spacing: IDEAppearance.Spacing.xs) {
                            Image(systemName: change.isCreation ? "plus.circle" : "doc.text")
                                .foregroundStyle(change.isCreation ? IDEAppearance.ColorToken.gitAdded : IDEAppearance.ColorToken.gitModified)
                            Text(change.path)
                                .font(IDEAppearance.Typography.monoSmall)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            if isConflict {
                                Text("changed since")
                                    .font(IDEAppearance.Typography.caption)
                                    .foregroundStyle(IDEAppearance.ColorToken.error)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show what changed")
                    .accessibilityIdentifier(IDEACPAccessibility.change(change.path))
                    .accessibilityLabel("Show changes in \(change.path)")
                    IDEAgentCopyPathButton(path: change.path) { agent.showToast(.copyFailed(change.path)) }
                }
            }
        }
        .padding(.top, IDEAppearance.Spacing.xs)
    }
}

/// The question on a command's card: what will run, where, why, and anything worth a second look.
struct IDEAgentApprovalView: View {
    let request: ApprovalRequest
    let decide: (ApprovalDecision) -> Void
    /// Approves this call and also changes what is asked from now on (an "always allow" rule, or Accept Edits).
    let approveWith: (IDEAgentConversation.ApprovalShortcut) -> Void
    /// Told when the diff header's Copy Path could not write to the pasteboard.
    var onCopyFailed: (String) -> Void = { _ in }

    @State private var command: String
    @State private var isEditing = false
    @State private var isDenying = false
    @State private var note = ""

    init(
        request: ApprovalRequest, decide: @escaping (ApprovalDecision) -> Void,
        approveWith: @escaping (IDEAgentConversation.ApprovalShortcut) -> Void,
        onCopyFailed: @escaping (String) -> Void = { _ in }
    ) {
        self.request = request
        self.decide = decide
        self.approveWith = approveWith
        self.onCopyFailed = onCopyFailed
        _command = State(initialValue: request.command)
    }

    private func submitDecision() {
        decide(isEditing && command != request.command ? .approveEditing(command) : .approve)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Label(request.title, systemImage: request.diff == nil ? "terminal" : "doc.badge.gearshape")
                .font(IDEAppearance.Typography.sectionHeader)
            if let reason = request.reason, !reason.isEmpty {
                Text(reason)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let diff = request.diff {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Text(request.command)
                        .font(IDEAppearance.Typography.monoSmall)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    if let path = IDEAgentPathCopy.path(fromUnifiedDiff: diff) {
                        IDEAgentCopyPathButton(path: path) { onCopyFailed(path) }
                    }
                }
                IDEAgentDiffView(diff: diff)
            } else if isEditing {
                IDETextField(text: $command, placeholder: "Command", font: IDEAppearance.Typography.monoSmall, axis: .vertical)
                    .lineLimit(3...8)
                    .frame(minHeight: 54, maxHeight: 140)
            } else {
                Text(request.command)
                    .font(IDEAppearance.Typography.monoSmall)
                    .textSelection(.enabled)
                    .padding(IDEAppearance.Spacing.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(IDEAppearance.ColorToken.editor)
                    .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
            }
            if let directory = request.workingDirectory {
                Text("in \(directory)")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            ForEach(request.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(request.notes, id: \.self) { text in
                Label(text, systemImage: "info.circle")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isDenying {
                IDETextField(
                    text: $note,
                    placeholder: "Tell the agent why or what to do instead (optional)",
                    font: IDEAppearance.Typography.caption
                ) {
                    decide(.deny(note: note))
                }
            }
            HStack {
                Button(request.diff == nil ? "Run" : "Apply", action: submitDecision)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier(IDEACPAccessibility.approvalAllow)
                if request.editableArgument != nil {
                    Button(isEditing ? "Done Editing" : "Edit…") { isEditing.toggle() }
                        .controlSize(.small)
                }
                alwaysAllowMenu
                Button(isDenying ? (request.diff == nil ? "Send Denial" : "Send Rejection") : (request.diff == nil ? "Deny…" : "Reject…")) {
                    if isDenying { decide(.deny(note: note)) } else { isDenying = true }
                }
                .controlSize(.small)
                .accessibilityIdentifier(IDEACPAccessibility.approvalDeny)
                Spacer()
            }
        }
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .padding(IDEAppearance.Spacing.sm)
        .background(IDEAppearance.ColorToken.card)
    }
}

extension IDEAgentApprovalView {
    private var suggestedRule: PermissionRule? { request.suggestedRule.flatMap(PermissionRule.init(parsing:)) }

    /// "git status:*" as the user thinks of it: "git status …".
    private func described(_ rule: PermissionRule) -> String {
        (rule.pattern ?? rule.tool).replacing(":*", with: " …")
    }

    @ViewBuilder fileprivate var alwaysAllowMenu: some View {
        if request.diff != nil {
            Menu("Always…") {
                Button("Accept all edits in this chat") { approveWith(.acceptEdits) }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            .help("Apply this edit, and stop asking about edits in this chat")
        } else if let rule = suggestedRule {
            Menu("Always…") {
                Button("Allow “\(described(rule))” in this chat") { approveWith(.allowForChat(rule)) }
                Button("Always allow “\(described(rule))” in this project") { approveWith(.allowInProject(rule)) }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            .help("Run this command, and stop asking about commands like it")
        }
    }
}

struct IDEAgentToolCard: View {
    let name: String
    let entry: IDEAgentEntry
    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.pinnedConversation) private var pinned
    @State private var isExpanded = false

    private var chat: IDEAgentConversation { workspace.agent.shown(pinned) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    IDEDisclosureChevron(
                        isExpanded: isExpanded,
                        size: IDEAppearance.IconSize.breadcrumbChevron
                    )
                    Text(IDEAgentToolSummary.title(name: name, arguments: entry.text))
                        .font(IDEAppearance.Typography.monoSmall)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let outcome = entry.approvalOutcome ?? entry.questionOutcome ?? entry.elicitationOutcome {
                        let isRefused = outcome == "Denied" || outcome == "Declined"
                        Text(outcome)
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(isRefused ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                    }
                    statusIcon
                    if entry.subagentID == nil, let callID = entry.callID,
                       chat.runningChildCalls[callID] != nil {
                        Button("Stop") { chat.stopSubagentsForCall(callID) }
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .help("Stop this subagent and leave the rest of the run going")
                    }
                }
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, IDEAppearance.Spacing.xs + 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(IDEACPAccessibility.tool(entry.callID ?? name))

            if let request = entry.approval, entry.output == nil {
                Divider().overlay(IDEAppearance.ColorToken.border)
                IDEAgentApprovalView(
                    request: request,
                    decide: { chat.decide(callID: request.callID, child: entry.subagentID, $0) },
                    approveWith: { shortcut in
                        chat.approve(
                            callID: request.callID, child: entry.subagentID, shortcut: shortcut)
                    },
                    onCopyFailed: { workspace.agent.showToast(.copyFailed($0)) })
            }

            if let question = entry.question, entry.output == nil {
                Divider().overlay(IDEAppearance.ColorToken.border)
                IDEAgentQuestionView(question: question) { answer in
                    chat.answer(callID: question.callID, child: entry.subagentID, text: answer)
                }
            }

            if let elicitation = entry.elicitation, entry.output == nil {
                Divider().overlay(IDEAppearance.ColorToken.border)
                IDEAgentQuestionView(
                    question: UserQuestion(
                        callID: elicitation.toolCallId ?? entry.callID ?? "",
                        question: elicitation.message.isEmpty ? elicitation.title : elicitation.message)
                ) { answer in
                    chat.answerElicitation(
                        callID: elicitation.toolCallId ?? entry.callID ?? "", text: answer)
                }
            }

            // A running command shows its output as it arrives; a finished one, in full on request.
            if isExpanded || (!entry.liveOutput.isEmpty && entry.output == nil) {
                Divider().overlay(IDEAppearance.ColorToken.border)
                Text(entry.displayedOutput ?? "Running…")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(entry.output?.isError == true ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.foreground)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(IDEAppearance.Spacing.sm)
                    // A huge file read must not make the transcript heavy; the model got all of it.
                    .frame(maxHeight: 240)
            }

            if !entry.subagentIDs.isEmpty {
                Divider().overlay(IDEAppearance.ColorToken.border)
                IDEAgentSubagentStrips(ids: entry.subagentIDs)
            }
        }
        .background(entry.output?.isError == true
            ? IDEAppearance.ColorToken.error.opacity(0.1) : IDEAppearance.ColorToken.card.opacity(IDEAppearance.Opacity.dimmed))
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
    }

    @ViewBuilder private var statusIcon: some View {
        if let output = entry.output {
            if output.isError {
                // The word travels with the icon, so a failed call does not depend on its colour.
                Label("Failed", systemImage: "xmark.circle.fill")
                    .font(IDEAppearance.Typography.caption.weight(.semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            } else {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        } else {
            ProgressView().controlSize(.mini)
        }
    }
}

/// The model's `ask_user` question: suggested answers as buttons, a field for any other, and Skip.
struct IDEAgentQuestionView: View {
    let question: UserQuestion
    let answer: (String?) -> Void
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Label(question.question, systemImage: "questionmark.bubble")
                .font(IDEAppearance.Typography.body)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(question.options, id: \.self) { option in
                Button(option) { answer(option) }
                    .controlSize(.small)
            }
            HStack {
                IDETextField(text: $text, placeholder: "Your answer", font: IDEAppearance.Typography.caption, onSubmit: send)
                Button("Send", action: send)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Skip") { answer(nil) }
                    .controlSize(.small)
            }
        }
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .padding(IDEAppearance.Spacing.sm)
        .background(IDEAppearance.ColorToken.card)
    }

    private func send() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        answer(trimmed)
    }
}
