import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI
import UniformTypeIdentifiers

/// The agent tool window: transcript, tool-call cards, composer and the settings sheet.
struct IDEAgentPanel: View {
    let agent: IDEAgentController
    var placement: IDEAgentPlacement = .docked
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSettingsPresented = false
    @State private var showsThreads = false
    @State private var isHistoryPresented = false
    @State private var isDelegating = false
    @State private var isActivityPresented = false
    @State private var lastEscape: Date?
    @State private var composerState = IDEAgentComposerState()
    @State private var composerHeight: CGFloat = 22
    @State private var acceptRequest = 0
    @State private var isDiscardWorktreePresented = false
    /// Work groups the user opened or closed, by group id; the others follow `isLive`.
    @State private var groupToggles: [UUID: Bool] = [:]
    @State private var openWhileLive = IDEAgentOpenWhileLiveGroups()
    /// Whether each card waiting on the user is on screen, as its row reports it. A card that never
    /// reported (not built yet, far below) counts as hidden after a moment.
    @State private var pendingVisibility: [UUID: Bool] = [:]
    @State private var scrollTarget: UUID?
    @State private var findQuery = ""
    @State private var findMatches: [UUID] = []
    @State private var findCurrent: UUID?
    @State private var findFocusRequest = 0
    @State private var scrollPosition = IDEAgentScrollPosition()

    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.pinnedConversation) private var pinned
    @Environment(\.showConversation) private var showConversation

    private var settings: IDEAgentSettings { agent.settings }

    /// The chat this panel shows: the one it is pinned to, else the project's selected chat.
    private var chat: IDEAgentConversation { agent.shown(pinned) }

    private func show(_ conversation: IDEAgentConversation) {
        if let showConversation { showConversation(conversation) } else { agent.select(conversation.id) }
    }

    private var isChecklistInInspector: Bool {
        placement == .aiMode && workspace.mode.showsAIInspector && workspace.mode.aiInspectorTab == .plan
    }

    var body: some View {
        VStack(spacing: 0) {
            let _ = IDEBodyDiagnostics.note("IDEAgentPanel")
            header
            if placement != .aiMode, showsThreads, let root = agent.projectRoot {
                ScrollView {
                    IDEAISessionGroupView(
                        group: .init(projectRoot: root.path, rows: agent.history), isCurrent: true, query: "",
                        showsHeader: false)
                        .padding(IDEAppearance.Spacing.sm)
                }
                .frame(maxHeight: 210)
                Divider()
            } else if placement != .aiMode, agent.conversations.count > 1 {
                IDEAgentTabsBar(agent: agent)
            }
            // The Plan tab beside the conversation shows the checklist, so the strip would say it twice.
            if !chat.todos.isEmpty, !isChecklistInInspector { IDEAgentTodoListView(items: chat.todos) }
            // AI mode has the Changes tab beside the conversation.
            if placement != .aiMode { IDEAgentChangesPill(agent: agent, openRequest: agent.changesRequest) }
            if agent.isFindBarOpen {
                IDEAgentFindBar(
                    query: $findQuery,
                    position: IDEAgentTranscriptFind.position(of: findCurrent, in: findMatches),
                    hasMatches: !findMatches.isEmpty, focusRequest: findFocusRequest,
                    step: stepFind, close: closeFind) { agent.isFindFieldFocused = $0 }
            }
            if placement == .aiMode, chat.entryCount == 0 {
                aiEmptyGreeting
                    .ideTransition(.move(edge: .top).combined(with: .opacity))
            } else if let child = chat.openSubagentID.flatMap({ chat.subagents[$0] }) {
                IDEAgentSubagentView(child: child, conversation: chat)
                    .id(child.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                IDEAgentTranscriptPane(
                    agent: agent, openSettings: { isSettingsPresented = true }, reveal: reveal,
                    groupToggles: $groupToggles, pendingVisibility: $pendingVisibility, scrollTarget: $scrollTarget,
                    findCurrent: findCurrent, openWhileLive: openWhileLive, scrollPosition: scrollPosition)
                    .ideTransition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if agent.isCommandsDrawerOpen, hasCommands {
                // A job's output is not observed (it can be printed thousands of times a second), so read it on a tick.
                TimelineView(.periodic(from: .now, by: chat.jobs.hasRunning ? 0.5 : 3_600)) { _ in
                    IDEAgentCommandsDrawer(
                        items: commandItems, close: { agent.isCommandsDrawerOpen = false }, showInTranscript: reveal,
                        stop: { chat.jobs.stop($0) }, rerun: { chat.rerunJob($0) })
                }
                .ideTransition(.move(edge: .bottom).combined(with: .opacity))
            }
            // One composer for both states: a field that moved between the empty greeting and
            // the transcript would be destroyed and recreated, dropping focus on the first send.
            IDEAgentComposerView(
                agent: agent, settings: settings, isAIMode: isAIMode, composerState: composerState,
                composerHeight: $composerHeight, acceptRequest: $acceptRequest, lastEscape: $lastEscape,
                openSettings: { isSettingsPresented = true },
                isPendingCardVisible: chat.pendingDecision.map { pendingVisibility[$0.id] ?? true } ?? true,
                pinned: pinned,
                showEntry: { scrollTarget = $0 })
            .equatable()
        }
        .onChange(of: agent.findRequest) { findFocusRequest += 1 }
        .onChange(of: findQuery) { findCurrent = nil }
        .onChange(of: chat.id) { findCurrent = nil }
        .task(id: FindKey(query: agent.isFindBarOpen ? findQuery : "", chat: chat.id, count: chat.entryCount)) {
            // Typing settles first; the transcript growing finds again without moving the view.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else {
                return
            }
            findMatches = IDEAgentTranscriptFind.matches(agent.isFindBarOpen ? findQuery : "", in: chat.entries)
            if findCurrent.map({ !findMatches.contains($0) }) ?? true {
                findCurrent = findMatches.first
                if let findCurrent { reveal(findCurrent) }
            }
        }
        .task(id: chat.pendingDecision?.id) {
            // A card that has not said whether it is on screen (its row was never built) is out of view.
            guard let id = chat.pendingDecision?.id else {
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled, pendingVisibility[id] == nil { pendingVisibility[id] = false }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(placement == .docked ? IDEAppearance.ColorToken.panel : Color.clear)
        // On send the empty session's greeting slides up and out, as in Chat. The welcome
        // backdrop lives one level up, in IDEAICodeView, so it fills the whole card.
        .ideAnimation(placement == .aiMode ? IDEAppearance.Motion.panel : nil, value: chat.entryCount == 0)
        .sheet(isPresented: $isSettingsPresented) {
            IDEAgentSettingsSheet(settings: settings, agent: agent)
        }
        .sheet(item: rewindRequest) { request in
            IDEAgentRewindSheet(agent: agent, request: request) { agent.rewindRequest = nil }
        }
        .sheet(isPresented: Bindable(agent).isShowingUsage) {
            IDEAgentUsageSheet(sources: .init(
                agentStore: agent.usageStore, projectRoot: agent.host?.agentProjectRoot?.path,
                chatStore: workspace.aiChat.usageStore)) { agent.isShowingUsage = false }
        }
        .sheet(isPresented: Bindable(agent).isShowingSchedules) {
            IDEAgentSchedulesSheet(agent: agent) { agent.isShowingSchedules = false }
        }
        .onChange(of: agent.settingsRequest) { isSettingsPresented = true }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 2) {
            headerTitle
            IDEACPProviderMenu(agent: agent) { isSettingsPresented = true }

            if chat.usage.inputTokens + chat.usage.outputTokens > 0 {
                Text("\(IDEAgentFormat.tokens(chat.usage.inputTokens + chat.usage.outputTokens)) tokens"
                    + (chat.cost.map { " · ~" + IDEAgentPrices.format($0) } ?? ""))
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .help("Input \(chat.usage.inputTokens) (\(chat.usage.cachedInputTokens) cached), output \(chat.usage.outputTokens)"
                        + (chat.cost == nil ? "" : "\nCost is an estimate from the price table in Settings ▸ Agent."))
                    .padding(.trailing, IDEAppearance.Spacing.xs)
            }
            if placement != .aiMode {
                IDEIconButton(systemImage: "square.and.pencil",
                              help: IDEMenuShortcuts.label("New Chat", key: IDEMenuShortcuts.displayString(for: .newAgentChat)),
                              isDisabled: chat.entryCount == 0 && !chat.isRunning) {
                    agent.newConversation()
                }
                .contextMenu {
                    Button("New Chat in Worktree…") {
                        agent.startWorktreeConversation(title: chat.customTitle ?? "")
                    }
                    if agent.isWorktreeChat && chat.delegation == nil {
                        Button("Discard Worktree…", role: .destructive) {
                            isDiscardWorktreePresented = true
                        }
                    }
                }
                .confirmationDialog(
                    "Discard this chat's worktree?",
                    isPresented: $isDiscardWorktreePresented,
                    titleVisibility: .visible
                ) {
                    Button("Discard Worktree", role: .destructive) {
                        agent.discardWorktreeConversation()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Removes the worktree folder and deletes its branch. The chat keeps its transcript.")
                }
                IDEIconButton(systemImage: "list.bullet", help: "Toggle Threads", isActive: showsThreads) {
                    showsThreads.toggle()
                }
                IDEIconButton(systemImage: "clock.arrow.circlepath", help: "Earlier Chats", isActive: isHistoryPresented) {
                    isHistoryPresented.toggle()
                }
                .popover(isPresented: $isHistoryPresented, arrowEdge: .bottom) {
                    IDEAgentHistoryPopover(agent: agent) { isHistoryPresented = false }
                }
                .onAppear { agent.restoreLatestIfNeeded() }
            }
            if hasCommands {
                let running = chat.jobs.running.count
                IDEIconButton(
                    systemImage: "terminal",
                    help: running == 0 ? "Commands this chat ran, with their output"
                        : running == 1 ? "1 command is still running" : "\(running) commands are still running",
                    isActive: agent.isCommandsDrawerOpen
                ) {
                    IDEAppearance.Motion.animate(IDEAppearance.Motion.standard) { agent.isCommandsDrawerOpen.toggle() }
                }
                .overlay(alignment: .topTrailing) {
                    if running > 0 {
                        Circle().fill(IDEAppearance.ColorToken.warning).frame(width: 6, height: 6).allowsHitTesting(false)
                    }
                }
            }
            IDEIconButton(systemImage: "person.2", help: "Delegate Tasks", isActive: agent.workers.busy) {
                isDelegating = true
            }
            .sheet(isPresented: $isDelegating) {
                IDEAgentWorkerSheet(agent: agent) { isSettingsPresented = true }
            }
            IDEIconButton(systemImage: "list.bullet.rectangle", help: "Agent Activity", isActive: isActivityPresented) {
                isActivityPresented.toggle()
            }
            .popover(isPresented: $isActivityPresented, arrowEdge: .bottom) {
                IDEAgentActivityView(agent: agent, open: { conversation, entry in
                    show(conversation)
                    isActivityPresented = false
                    if let entry { reveal(entry) }
                }, openScheduled: { id in
                    isActivityPresented = false
                    if pinned != nil {
                        // Resuming selects a chat in the project's own panel, which this view must not move.
                        agent.showToast(.init(title: "Open this chat from the thread list."))
                    } else {
                        agent.resume(id)
                    }
                }, openChanges: { conversation in
                    isActivityPresented = false
                    workspace.agentEntry.reviewChanges(conversationID: conversation.id)
                }, openSubagent: { conversation, id in
                    show(conversation)
                    conversation.openSubagentID = id
                    isActivityPresented = false
                })
                .frame(width: 440, height: 360)
            }
            if placement == .docked {
                IDEIconButton(systemImage: "arrow.up.left.and.arrow.down.right", help: "Expand over the editor") {
                    expandOverEditor()
                }
            }
            if placement == .aiMode {
                // Files already open in the editor come back beside the conversation, as they were left.
                if workspace.hasOpenDocuments, !workspace.mode.showsChatEditor {
                    IDEIconButton(systemImage: "rectangle.split.2x1", help: "Show Editor Beside Chat") {
                        workspace.mode.showEditorBesideChat()
                    }
                }
                IDEIconButton(
                    systemImage: "square.and.arrow.up", help: "Export Chat as Markdown…", isDisabled: chat.entryCount == 0
                ) { agent.exportTranscript(in: pinned) }
            }
            // AI mode's toolbar already has Settings.
            if placement != .aiMode {
                IDEIconButton(systemImage: "gearshape", help: "Agent Settings", isActive: isSettingsPresented) {
                    isSettingsPresented = true
                }
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    @ViewBuilder private var headerTitle: some View {
        if placement == .docked {
            IDEPanelTitle("Agent")
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if agent.conversations.count < 2 || placement == .aiMode {
            Text(chat.isEmpty ? "New session" : chat.title)
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
        } else {
            Spacer(minLength: 0)
        }
    }

    private func expandOverEditor() {
        if reduceMotion {
            agent.expandOverEditor()
        } else {
            IDEAppearance.Motion.animate(IDEAppearance.Motion.standard) { agent.expandOverEditor() }
        }
    }

    private var commandItems: [IDEAgentCommandItem] { chat.commandItems }

    /// Whether the chat ran a command, by tool name only, so the header does not parse arguments on every
    /// streamed update. `hasCommandEntries` changes only when an entry is added, so a streamed flush does not
    /// evaluate the header.
    private var hasCommands: Bool {
        !chat.jobs.all.isEmpty || chat.hasCommandEntries
    }

    // MARK: - Find

    private struct FindKey: Hashable {
        var query: String
        var chat: UUID
        var count: Int
    }

    private func stepFind(_ step: Int) {
        guard let next = IDEAgentTranscriptFind.next(after: findCurrent, by: step, in: findMatches) else {
            return
        }
        findCurrent = next
        reveal(next)
    }

    private func closeFind() {
        agent.isFindBarOpen = false
        findCurrent = nil
        findMatches = []
        agent.isFindFieldFocused = false
        agent.composerFocusRequest += 1
    }

    /// Scrolls to an entry, opening the work group it is folded into first.
    private func reveal(_ entryID: UUID) {
        chat.openSubagentID = nil
        let rows = IDEAgentTranscriptRows.make(chat.entries, isRunning: chat.isRunning, paths: chat.editedPaths)
        guard let rowID = IDEAgentTranscriptRows.rowID(containing: entryID, in: rows) else {
            return
        }
        if rowID != entryID, groupToggles[rowID] != true {
            groupToggles[rowID] = true
            // The group's cards exist only after it has opened.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                scrollTarget = entryID
            }
        } else {
            scrollTarget = entryID
        }
    }

    /// The rewind request, for the chat this panel shows only: another view of the project may be asking about a
    /// different chat.
    private var rewindRequest: Binding<IDEAgentRewindRequest?> {
        Binding(
            get: { agent.rewindRequest.flatMap { $0.conversationID == nil || $0.conversationID == chat.id ? $0 : nil } },
            set: { agent.rewindRequest = $0 })
    }

    // MARK: - Composer

    private var isAIMode: Bool { placement == .aiMode }

    // MARK: - AI mode's empty session

    /// The greeting above the composer while the session is empty. The composer itself lives
    /// outside this branch so the field keeps focus when the first message is sent.
    private var aiEmptyGreeting: some View {
        VStack(spacing: IDEAppearance.Spacing.lg) {
            Spacer(minLength: 0)
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 26))
                .foregroundStyle(IDEAppearance.ColorToken.accent)
            Text(workspace.project.rootURL.map { "What should we do in \($0.lastPathComponent)?" } ?? "Let's build something")
                .font(IDEAppearance.Typography.brandTitle)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .multilineTextAlignment(.center)
            if let hint = workspace.aiMode.modelSetupHint(for: .code, in: pinned) {
                IDEAISetupButton(hint: hint) { workspace.aiMode.requestModelSetup(for: .code) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
