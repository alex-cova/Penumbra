import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI

struct IDEAgentEntryView: View {
    let entry: IDEAgentEntry

    var body: some View {
        switch entry.kind {
        case .user:
            IDEAgentUserRow(entry: entry)
        case .assistant:
            IDEAgentAssistantText(entry: entry)
        case .toolCall(let name) where name == "exit_plan_mode":
            IDEAgentPlanCard(entry: entry)
        case .toolCall(let name):
            IDEAgentToolCard(name: name, entry: entry)
        case .changes:
            IDEAgentChangesCard(entry: entry)
        case .notice:
            if let target = entry.mcpSignIn {
                IDEAgentMCPSignInNotice(entry: entry, target: target)
            } else {
                IDEAgentNoticeText(text: entry.text)
            }
        case .subagent:
            IDEAgentSubagentStrips(ids: entry.subagentIDs)
        case .error:
            IDEAgentErrorRow(entry: entry)
        }
    }
}

/// A failed send. Network failures offer Retry, which sends the same message again.
struct IDEAgentErrorRow: View {
    let entry: IDEAgentEntry
    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.pinnedConversation) private var pinned

    private var chat: IDEAgentConversation { workspace.agent.shown(pinned) }
    private var isNewest: Bool { !chat.isRunning && chat.lastEntryID == entry.id }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            // A word as well as a colour, so a failure reads without relying on red.
            Label(entry.canResume ? "Interrupted" : "Failed", systemImage: "exclamationmark.triangle.fill")
                .font(IDEAppearance.Typography.caption.weight(.semibold))
                .foregroundStyle(IDEAppearance.ColorToken.error)
            Text(entry.text)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            // The newest error has its buttons at the message box (`IDEAgentFailedBanner`); an older one keeps them.
            if entry.canRetry, !isNewest {
                Button("Retry") { chat.retry() }
                    .controlSize(.small)
                    .disabled(chat.isRunning || chat.isCompacting)
                    .help("Send this message again")
            }
            if entry.canResume, !isNewest {
                Button("Resume") { chat.resume() }
                    .controlSize(.small)
                    .disabled(chat.isRunning || chat.isCompacting)
                    .help("Carry on from the last saved step")
            }
        }
        .padding(IDEAppearance.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(IDEAppearance.ColorToken.error.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// One of the user's messages, with Rewind and Fork when the pointer is over it.
struct IDEAgentUserRow: View {
    let entry: IDEAgentEntry
    @Environment(IDEWorkspace.self) private var workspace
    @State private var isHovering = false
    @FocusState private var isControlFocused: Bool
    @Environment(\.pinnedConversation) private var pinned
    @Environment(\.showConversation) private var showConversation

    private var agent: IDEAgentController { workspace.agent }
    private var chat: IDEAgentConversation { agent.shown(pinned) }
    private var canGoBack: Bool { chat.canRewind(to: entry) }

    var body: some View {
        IDEAgentUserMessage(entry: entry)
            .onHover { isHovering = $0 }
            .overlay(alignment: .topTrailing) {
                if canGoBack {
                    // In the tree whether or not the pointer is here, so the keyboard reaches them; they show
                    // while the pointer is over the message or one of them has focus.
                    HStack(spacing: 2) {
                        control("arrow.uturn.backward", "Rewind to before this message…") {
                            agent.rewindRequest = IDEAgentRewindRequest(entryID: entry.id, conversationID: chat.id)
                        }
                        control("arrow.triangle.branch", "Fork a new chat from before this message") {
                            let source = chat.id
                            let entryID = entry.id
                            let show = showConversation
                            Task {
                                // A pinned view keeps the project's selection where it is and shows the fork itself.
                                let created = await agent.fork(source, before: entryID, selecting: show == nil)
                                if let show, let created { show(created) }
                            }
                        }
                    }
                    .focused($isControlFocused)
                    .padding(IDEAppearance.Spacing.xs)
                    .opacity(isHovering || isControlFocused ? 1 : 0)
                    .allowsHitTesting(isHovering || isControlFocused)
                }
            }
    }

    private func control(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: IDEAppearance.IconSize.toolbarGlyph - 1))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(width: 22, height: 20)
                .background(IDEAppearance.ColorToken.controlHover)
                .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The message itself, apart from the row's hover: finding its file links looks each one up on disk,
/// which the pointer crossing the row must not repeat.
private struct IDEAgentUserMessage: View {
    let entry: IDEAgentEntry
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDEAgentBubbleLayout {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                IDEAgentFileChips.text(
                    IDEAgentFormat.userMessage(entry.text) { path in
                        guard let root = workspace.project.rootURL else {
                            return false
                        }
                        return IDEAgentFileLinks.resolve(path, under: root) != nil
                    }) { IDEAgentFileChips.isProjectFile($0, in: workspace) }
                    .tint(IDEAppearance.ColorToken.accent)
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .textSelection(.enabled)
                    .environment(\.openURL, IDEAgentFileChips.openAction(workspace))
                if !entry.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(entry.attachments, id: \.self) { attachment in
                            Label(attachment, systemImage: "paperclip")
                                .font(IDEAppearance.Typography.caption)
                                .foregroundStyle(IDEAppearance.ColorToken.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                if let detail = entry.detail {
                    DisclosureGroup("What the agent was sent") {
                        Text(detail)
                            .font(IDEAppearance.Typography.monoSmall)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            }
            .padding(IDEAppearance.Spacing.sm)
            .background(IDEAppearance.ColorToken.card)
            .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
            // The request sits at the trailing edge on its own surface; answers stay plain and leading.
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Your message")
        }
    }
}

/// Puts its one child at the trailing edge, as wide as its content up to `fraction` of the width it is offered:
/// the user's message as a bubble that never spans the whole column.
struct IDEAgentBubbleLayout: Layout {
    var fraction: CGFloat = 0.85

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else {
            return .zero
        }
        let width = proposal.width ?? child.sizeThatFits(.unspecified).width
        let size = child.sizeThatFits(ProposedViewSize(width: width * fraction, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else {
            return
        }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width * fraction, height: nil))
        child.place(
            at: CGPoint(x: bounds.maxX - size.width, y: bounds.minY), anchor: .topLeading,
            proposal: ProposedViewSize(width: size.width, height: size.height))
    }
}

struct IDEAgentEmptyState: View {
    let agent: IDEAgentController
    let openSettings: () -> Void

    private var settings: IDEAgentSettings { agent.settings }
    @Environment(\.showConversation) private var showConversation
    private var chooser: IDEACPAgentChooser {
        IDEACPAgentChooser(agent: agent, openSettings: openSettings, pinned: pinned, show: showConversation)
    }
    @Environment(\.pinnedConversation) private var pinned
    private var isNative: Bool { agent.shown(pinned).resolvedACPAgentID == nil }

    /// The scroll view's height, so content shorter than it stays centred.
    @State private var viewportHeight: CGFloat = 0

    var body: some View {
        // Scrolls when the panel is shorter than its content (a short window, a long suggestion
        // list) instead of growing the layout.
        ScrollView(.vertical) {
            VStack(spacing: IDEAppearance.Spacing.sm) {
                Image(systemName: "sparkles")
                    .font(.system(size: 22))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Text("Ask about this project")
                    .font(IDEAppearance.Typography.sectionHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                Text("The agent reads and searches the project, edits files, runs builds and tests, and checks problems. Edits apply right away and Revert Run undoes a whole run; every command asks you first.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .multilineTextAlignment(.center)
                // An external agent's chat never asks about API keys. A native chat offers the agents installed on
                // this Mac first; the API-key path (and its Keychain lookups) is only for a chat that stays native.
                if isNative {
                    let suggestions = chooser.suggestions
                    if suggestions.isEmpty {
                        if let hint = settings.setupHint {
                            Text(hint)
                                .font(IDEAppearance.Typography.caption)
                                .foregroundStyle(IDEAppearance.ColorToken.error)
                                .multilineTextAlignment(.center)
                            Button("Agent Settings…", action: openSettings)
                                .controlSize(.small)
                        }
                    } else {
                        IDEACPSuggestionList(suggestions: suggestions, use: chooser.use, openSettings: openSettings)
                    }
                }
            }
            .padding(IDEAppearance.Spacing.lg)
            .frame(maxWidth: .infinity, minHeight: viewportHeight)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { viewportHeight = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Agents found on this Mac, offered before Umbra Native's API and local models.
private struct IDEACPSuggestionList: View {
    let suggestions: [IDEACPAgentChooser.Suggestion]
    let use: (IDEACPAgentChooser.Suggestion) -> Void
    let openSettings: () -> Void

    var body: some View {
        VStack(spacing: IDEAppearance.Spacing.xs) {
            Text(suggestions.count == 1 ? "Found on this Mac" : "Agents found on this Mac")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            ForEach(suggestions) { suggestion in
                Button {
                    use(suggestion)
                } label: {
                    Label("Use \(suggestion.name)", systemImage: "terminal")
                        .frame(maxWidth: 220)
                }
                .controlSize(.regular)
                .help("Runs \(suggestion.commandLine) when you send a message. Umbra asks before the first start.")
            }
            Button("Use Umbra Native with an API key or local model…", action: openSettings)
                .buttonStyle(.link)
                .font(IDEAppearance.Typography.caption)
                .padding(.top, IDEAppearance.Spacing.xs)
        }
        .padding(.top, IDEAppearance.Spacing.sm)
    }
}

struct IDEAgentDisclosureCard: View {
    let settings: IDEAgentSettings
    /// The provider whose endpoint is being accepted; the global one when not given.
    var provider: IDEAgentProvider?

    var body: some View {
        let provider = provider ?? settings.provider
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Label("Your code leaves this Mac", systemImage: "network")
                .font(IDEAppearance.Typography.sectionHeader)
            Text("When you send a message, file contents the agent reads and the editor's problems are sent to \(settings.endpointHost(for: provider)). Nothing is sent before then.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button("Allow Sending to \(settings.endpointHost(for: provider))") { settings.acceptDisclosure(for: provider) }
                .controlSize(.small)
        }
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .padding(IDEAppearance.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(IDEAppearance.ColorToken.card)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
    }
}

/// One assistant message, drawn as Markdown blocks while it streams and once complete. Shared by
/// the agent's transcript and the Chat tab's. A message that links project files has a Files menu under it,
/// shown while the pointer is over the message or the menu has the keyboard: the way to reach those links
/// without a pointer.
struct IDEAgentAssistantText: View {
    let entry: IDEAgentEntry
    @Environment(IDEWorkspace.self) private var workspace
    @State private var isHovering = false
    @State private var files: [IDEAgentFileLinks.Reference] = []
    @FocusState private var isMenuFocused: Bool

    private struct FilesKey: Hashable {
        var text: String
        var isStreaming: Bool
        var root: URL?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
            // The same view while the message arrives and after, so its blocks keep their identity when it completes.
            IDEAgentMarkdownView(text: entry.text, isStreaming: entry.isStreaming)
            if !files.isEmpty {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    filesMenu
                        .opacity(isHovering || isMenuFocused ? 1 : 0)
                }
                .frame(height: 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onHover { isHovering = $0 }
        .task(id: FilesKey(text: entry.text, isStreaming: entry.isStreaming, root: workspace.project.rootURL)) {
            files = entry.isStreaming ? [] : IDEAgentFileLinks.references(in: entry.text, under: workspace.project.rootURL)
        }
    }

    private var filesMenu: some View {
        Menu {
            ForEach(files, id: \.self) { reference in
                Button(IDEAgentFileLinks.label(for: reference)) {
                    Task { await workspace.agentEntry.openCitedFile(reference) }
                }
            }
        } label: {
            Label(files.count == 1 ? "1 file" : "\(files.count) files", systemImage: "doc.on.doc")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .focused($isMenuFocused)
        .help("Open a file this message mentions")
        .accessibilityLabel("Files mentioned in this message")
    }
}

/// A line the transcript says on its own behalf (a summary, a stop reason): small and muted.
struct IDEAgentNoticeText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
