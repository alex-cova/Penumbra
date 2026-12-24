import AgentKit
import Foundation
import Observation

/// One window's agent: its conversations, the panel's visibility, and what the conversations share
/// (the saved-history list and the settings).
///
/// Each conversation reaches the window only through `IDEAgentHost`, held weakly, so a running
/// session never keeps the window alive; `teardown()` ends them all. The members below the
/// "Selected conversation" mark act on `selected`: they keep the call sites that predate tabs short.
@MainActor
@Observable
final class IDEAgentController {
    /// The chats, in tab order. Each can run on its own.
    private(set) var conversations: [IDEAgentConversation]
    private(set) var selectedID: UUID
    /// Which chat is changing which file, shared by all of them.
    @ObservationIgnored let fileClaims: IDEAgentFileClaims
    /// The commands and skills on offer.
    @ObservationIgnored private(set) var commandCatalog: IDEAgentCommandCatalog!
    /// The window's MCP servers, shared by its chats.
    @ObservationIgnored let mcp: IDEMCPManager
    /// The project's schedules (`/schedule`), run while this window has it open.
    let scheduler: IDEAgentScheduler
    /// Bumped by `/model`, so the panel opens its settings sheet.
    var settingsRequest = 0
    /// Bumped by ⌘F while the panel has the keyboard: the panel focuses its find bar.
    var findRequest = 0
    /// The find bar over the transcript is open. Kept here, not in the view, so a panel that is rebuilt
    /// (docked ↔ page) keeps it.
    var isFindBarOpen = false
    /// The commands drawer between the transcript and the message box is open.
    var isCommandsDrawerOpen = false
    /// The panel's find field has the keyboard, so ⌘F stays in the panel.
    @ObservationIgnored var isFindFieldFocused = false
    /// Set to show the rewind sheet (`/rewind`, a message's Rewind button, Esc Esc).
    var rewindRequest: IDEAgentRewindRequest?
    /// `/usage`: the sheet of token use and cost across saved chats.
    var isShowingUsage = false
    /// `/schedule` with no arguments: the project's schedules.
    var isShowingSchedules = false
    /// What this project's chats were asked, by project folder.
    @ObservationIgnored private var promptHistories: [String: IDEAgentPromptHistory] = [:]
    @ObservationIgnored private var promptStashes: [String: IDEAgentPromptStash] = [:]
    /// Whether the user is looking at this window (it is the key window). Without an answer, assume yes.
    @ObservationIgnored var isUserWatching: (() -> Bool)?
    /// Whether another window, the key one, is showing this chat of a project it does not own
    /// (`IDEAIProjectThreads.present`). That user is looking at it too.
    @ObservationIgnored var isPresentedElsewhere: ((UUID) -> Bool)?
    /// Tells the user something about a chat they are not looking at: the chat's id, a title, a detail.
    @ObservationIgnored var onNotify: ((_ chat: UUID, _ title: String, _ detail: String?, _ severity: IDENotificationSeverity) -> Void)?
    /// Opens Settings ▸ Agent (`/permissions`); set by the window.
    @ObservationIgnored var onOpenSettings: (() -> Void)?
    /// Saves an exported transcript: a save panel, unless a test replaces it.
    @ObservationIgnored var exportHandler: @MainActor (_ name: String, _ markdown: String) -> Void = IDEAgentController.presentSavePanel

    var isPanelVisible = false {
        didSet {
            guard oldValue != isPanelVisible else {
                return
            }
            if !isPanelVisible { isTemporarilyDocked = false }
            onPanelVisibilityChanged?()
            layoutChanged()
        }
    }
    /// AI mode's Code tab is on screen. Counts as the chat being open for notifications, without the
    /// docked panel, which would be a second view of the same chats.
    var isShownInAIMode = false

    /// The next chat to be used is a new one: what the latest saved conversation held is not loaded into it.
    func startFresh() { didRestore = true }
    /// Called when what a window session keeps of the agent changed: the chats, the selection, the panel.
    @ObservationIgnored var onLayoutChanged: (() -> Void)?
    @ObservationIgnored private var layoutNotificationsSuspended = false
    /// Called whenever the panel opens or closes, including during a restore (unlike `onLayoutChanged`).
    @ObservationIgnored var onPanelVisibilityChanged: (() -> Void)?
    /// Bumped when something fills the composer from outside, so the panel moves focus to it.
    var composerFocusRequest = 0
    /// Bumped to open the docked panel's Changes popover (`IDEAgentEntryController.reviewChanges`).
    var changesRequest = 0
    /// This project's saved conversations, newest first, for the history menu.
    private(set) var history: [SessionSummary] = []
    private(set) var archivedThreads: [SessionSummary] = []

    // A tab can be reused, and a new run can start while a context menu is open.
    func stopThread(tab: UUID, receipt: UUID) {
        guard let chat = conversations.first(where: { $0.id == tab }),
              chat.isRunning, chat.receiptID == receipt else { return }
        chat.stop()
    }

    func canArchive(_ chat: IDEAgentConversation) -> Bool {
        !chat.isRunning && !chat.changingWorktree && !chat.isAwaitingUser && !chat.isCompacting
            && !chat.isLooping && !chat.jobs.hasRunning && chat.subagents.live.isEmpty
            && chat.draft.isEmpty && chat.pendingImages.isEmpty && chat.queue.isEmpty
            && chat.delegation == nil && history.contains { $0.id == chat.conversationID }
    }

    func setArchived(_ archived: Bool, id: UUID) {
        guard let store, let root = projectRoot?.path,
              (archived ? history : archivedThreads).contains(where: { $0.id == id }) else { return }
        let open = conversations.first { $0.conversationID == id }
        if let open, !canArchive(open) { return }
        let marker = store.archiveMarker(id, root: root)
        do {
            if archived {
                try Data().write(to: marker, options: .atomic)
                releaseClosed(holding: id)
                if let open {
                    if conversations.count == 1 { addConversation() }
                    close(open.id, undoable: false)
                }
            } else {
                try FileManager.default.removeItem(at: marker)
            }
            refreshHistory()
            layoutChanged()
        } catch {
            showToast(.init(title: "Could not update archive", detail: error.localizedDescription, kind: .error))
        }
    }

    let settings: IDEAgentSettings

    @ObservationIgnored private weak var hostReference: (any IDEAgentHost)?
    /// The window this agent works in; weak, so a chat never keeps it alive.
    var host: (any IDEAgentHost)? {
        get { hostReference }
        set { hostReference = newValue }
    }
    @ObservationIgnored private let store: SessionStore?
    /// Where the usage view reads this window's chats.
    var usageStore: SessionStore? { store }
    @ObservationIgnored private let appPermissionsFile: URL?
    @ObservationIgnored private let clientFactory: @MainActor (IDEAgentSettings) throws -> any LLMClient
    /// Builds the client for a chat that has its own model choice (AI mode); tests replace it.
    @ObservationIgnored var choiceClientFactory: @MainActor (IDEAgentSettings, IDEAIModelChoice) throws -> any LLMClient = {
        try $0.makeClient(for: $1)
    } {
        didSet { for conversation in conversations { conversation.choiceClientFactory = choiceClientFactory } }
    }
    /// The model a new chat starts with. `nil` follows the global settings, which is the docked panel's
    /// behavior; AI mode sets it to what the user last picked.
    @ObservationIgnored var newChatChoice: IDEAIModelChoice?
    @ObservationIgnored private var didRestore = false
    /// The worktrees Umbra created for agent chats; tests point it at a temporary folder.
    let workers = IDEAgentWorkers()
    var worktreeStore = IDEAgentWorktreeStore.default()
    /// True while a Gradle run the agent started is going, so Stop ends that run and no other.
    @ObservationIgnored var isGradleRunActive = false
    @ObservationIgnored var isMavenRunActive = false

    /// Conversations live in Application Support, readable by the user alone.
    static func appStore() -> SessionStore? {
        (try? SessionStore.defaultDirectory(appFolder: "com.umbra.editor")).map(SessionStore.init)
    }

    init(
        settings: IDEAgentSettings = .shared,
        fileClaims: IDEAgentFileClaims = IDEAgentFileClaims(),
        store: SessionStore? = nil,
        appPermissionsFile: URL? = nil,
        commandsHome: URL? = nil,
        commandsAppSupport: URL? = nil,
        clientFactory: @escaping @MainActor (IDEAgentSettings) throws -> any LLMClient = { try $0.makeClient() }
    ) {
        self.fileClaims = fileClaims
        self.settings = settings
        self.store = store
        self.appPermissionsFile = appPermissionsFile
        self.clientFactory = clientFactory
        self.mcp = IDEMCPManager(store: settings.mcp)
        self.scheduler = IDEAgentScheduler(store: store)
        let first = IDEAgentConversation(
            settings: settings, store: store, appPermissionsFile: appPermissionsFile, clientFactory: clientFactory)
        conversations = [first]
        selectedID = first.id
        IDEAgentBundledSkills.seed(appSupport: commandsAppSupport)
        commandCatalog = IDEAgentCommandCatalog(
            root: { [weak self] in self?.host?.agentProjectRoot },
            loadsUserFolders: { settings.loadsUserSkills },
            home: commandsHome,
            appSupport: commandsAppSupport,
            disabledSkills: { settings.disabledSkills })
        wire(first)
    }

    private func wire(_ conversation: IDEAgentConversation) {
        conversation.host = host
        conversation.choiceClientFactory = choiceClientFactory
        conversation.fileClaims = fileClaims
        conversation.commandCatalog = commandCatalog
        conversation.mcp = mcp
        conversation.onRunStarted = { [weak self, weak conversation] in
            guard let self, let conversation, let root = conversation.effectiveRoot?.resolvingSymlinksInPath() else {
                return
            }
            for other in self.conversations where other.id != conversation.id && other.isRunning {
                guard other.effectiveRoot?.resolvingSymlinksInPath() == root else { continue }
                other.markSharedCheckout()
                conversation.markSharedCheckout()
            }
        }
        conversation.onPersisted = { [weak self] in
            self?.refreshHistory()
            self?.layoutChanged()
        }
        conversation.willSend = { [weak self, weak conversation] in
            guard let self, let conversation else {
                return
            }
            self.loadPendingIfNeeded(conversation)
            if conversation.id == self.selectedID { self.restoreLatestIfNeeded() }
        }
        conversation.onAttention = { [weak self, weak conversation] attention in
            guard let self, let conversation else {
                return
            }
            if case .finished(let ending, _) = attention {
                self.scheduler.runEnded(
                    conversationID: conversation.conversationID, ending: ending,
                    filesChanged: IDEAIChangedFiles.summarize(conversation.transcriptChanges.cards).filter { !$0.isReverted }.count,
                    cost: conversation.cost, iterationLimit: self.settings.iterationCap)
            }
            self.notify(attention, from: conversation)
        }
        conversation.onRunFinished = { [weak self, weak conversation] in
            guard let self, let conversation, conversation.id != self.selectedID else {
                return
            }
            conversation.isUnread = true
        }
    }

    /// The conversation the panel shows.
    /// The chat a panel shows: the one it is pinned to when that is one of this controller's chats, else the
    /// selected one. A pinned panel (a thread of this project viewed from another window,
    /// `IDEAIProjectConversation`) keeps its chat when the project's own selection moves.
    func shown(_ pinned: IDEAgentConversation?) -> IDEAgentConversation {
        if let pinned, conversations.contains(where: { $0 === pinned }) { return pinned }
        return selected
    }

    var selected: IDEAgentConversation {
        conversations.first { $0.id == selectedID } ?? conversations[0]
    }

    /// The chat was expanded over the editor (`settings.opensAsPage`), and a file link was followed: it sits
    /// beside the editor until it is expanded again or closed. The saved choice is untouched, so a new window
    /// and the next launch still open the page. Not saved.
    var isTemporarilyDocked = false

    /// Whether the chat is drawn as the side panel rather than over the editor.
    var isDocked: Bool { !settings.opensAsPage || isTemporarilyDocked }

    /// True while the chat covers the editor area. Docked beside the editor it never does, and then
    /// opening a file or another tab leaves it alone.
    var coversEditor: Bool { isPanelVisible && !isDocked }

    /// Closes the chat if it is open as a page (what choosing an editor tab or file does).
    func dismissPage() {
        if coversEditor { isPanelVisible = false }
    }

    /// Puts the page chat beside the editor for now, so the file that was just opened can be read next to it.
    func dockTemporarily() {
        guard coversEditor else {
            return
        }
        isTemporarilyDocked = true
    }

    /// Expands the chat over the editor and remembers the choice.
    func expandOverEditor() {
        isTemporarilyDocked = false
        settings.opensAsPage = true
    }

    /// Opens the chat and puts the caret in the composer.
    func showPanel() {
        isPanelVisible = true
        composerFocusRequest += 1
    }

    func attach(host: any IDEAgentHost) {
        self.host = host
        for conversation in conversations { conversation.host = host }
        mcp.presentationAnchor = { [weak host] in host?.agentPresentationAnchor() }
        scheduler.controller = self
        scheduler.start()
    }

    /// Cancels every run and drops the sessions. A session that outlives its window would keep the
    /// workspace alive through its tools.
    func teardown() {
        workers.cancelPending()
        scheduler.stop()
        releaseClosed()
        toastTask?.cancel()
        for conversation in conversations { conversation.teardown() }
        mcp.shutdown()
        host = nil
    }

    var projectRoot: URL? { host?.agentProjectRoot }

    /// What Settings ▸ Agent ▸ Permissions lists and edits.
    func makePermissionsModel() -> IDEAgentPermissionsModel {
        IDEAgentPermissionsModel(projectRoot: { [weak self] in self?.host?.agentProjectRoot }, appFile: appPermissionsFile)
    }

    /// The project's memory file for Settings ▸ Agent ▸ Memory, if there is a store behind it.
    var memoryFile: URL? {
        guard let store, let root = host?.agentProjectRoot else {
            return nil
        }
        return ProjectMemory.url(in: store.projectDirectory(for: root.path))
    }

    /// Deletes the project's memories. The running session keeps what it loaded; the next one
    /// starts with none.
    func deleteMemories() {
        guard let file = memoryFile else {
            return
        }
        try? FileManager.default.removeItem(at: file)
    }

    var activeThreadCount: Int {
        conversations.filter {
            $0.isRunning || $0.changingWorktree || $0.jobs.hasRunning || $0.isLooping || !$0.subagents.live.isEmpty
        }.count
    }

    /// Save interrupted sessions against the outgoing root, before the bridge points elsewhere.
    func detachProjectThreads() {
        workers.cancelPending()
        releaseClosed()
        let previous = conversations
        withoutLayoutNotifications {
            let fresh = addConversation()
            conversations = [fresh]
            previous.forEach { $0.teardown() }
            history = []
            archivedThreads = []
            didRestore = false
        }
    }

    // MARK: - History

    /// Brings back the project's most recent conversation the first time the agent is used in a
    /// window. Reverting its changes is not offered: checkpoints do not survive a relaunch.
    func restoreLatestIfNeeded() {
        guard !didRestore else {
            return
        }
        didRestore = true
        refreshHistory()
        guard selected.isEmpty, !selected.isRunning, let latest = history.first else {
            return
        }
        resume(latest.id)
    }

    func refreshHistory() {
        guard let store, let root = host?.agentProjectRoot else {
            history = []
            archivedThreads = []
            return
        }
        let rows = store.list(projectRoot: root.path)
        let archived = store.archivedIDs(root: root.path)
        archivedThreads = rows.filter { archived.contains($0.id) }
        history = rows.filter { !archived.contains($0.id) }
    }

    /// Shows a saved conversation: in the tab that already has it, else in the selected chat if that is
    /// empty, else in a new one. Never over a chat that has something in it.
    func resume(_ id: UUID) {
        if let root = projectRoot?.path,
           let address = IDEAIProjectThreads.shared.address(root: root, session: id, excluding: self) {
            IDEAIProjectThreads.shared.focus(address)
            return
        }
        if let store, let root = projectRoot, store.isArchived(id, root: root.path) { return }
        // A chat closed a moment ago is opened from disk now; its Undo would bring back a second tab of it.
        releaseClosed(holding: id)
        if let open = conversations.first(where: { $0.conversationID == id }) {
            select(open.id)
            didRestore = true
            return
        }
        guard let store, let root = host?.agentProjectRoot, let snapshot = store.load(id, projectRoot: root.path) else {
            return
        }
        let target = selected.isEmpty && !selected.isRunning ? selected : addConversation()
        target.load(snapshot)
        didRestore = true
    }

    /// The chat holding a saved conversation, opened beside the others without selecting it: for a view that shows
    /// it pinned (`IDEAgentPanel`'s `pinnedConversation`) and so must leave this controller's own selection alone.
    /// Never reuses the selected chat, empty or not.
    func openWithoutSelecting(_ id: UUID) -> IDEAgentConversation? {
        if let root = projectRoot?.path, store?.isArchived(id, root: root) == true { return nil }
        releaseClosed(holding: id)
        if let open = conversations.first(where: { $0.conversationID == id }) {
            markViewed(open)
            return open
        }
        guard let store, let root = host?.agentProjectRoot, let snapshot = store.load(id, projectRoot: root.path) else {
            return nil
        }
        let created = addConversation(selecting: false)
        created.load(snapshot)
        didRestore = true
        return created
    }

    /// A view starts showing `conversation` without selecting it: what selecting does for the chat itself (it is
    /// read, a restored one is loaded from disk) and nothing to the selection.
    func markViewed(_ conversation: IDEAgentConversation) {
        guard conversations.contains(where: { $0 === conversation }) else { return }
        conversation.isUnread = false
        loadPendingIfNeeded(conversation)
    }

    /// Deletes a saved conversation. A chat showing it is closed, unless it is running.
    func deleteConversation(_ id: UUID) {
        guard let store, let root = host?.agentProjectRoot else {
            return
        }
        releaseClosed(holding: id)
        if let open = conversations.first(where: { $0.conversationID == id }) {
            guard !open.isRunning else {
                return
            }
            close(open.id, undoable: false)
        }
        // The originals kept for its runs go with it.
        if let snapshot = store.load(id, projectRoot: root.path) {
            let blobs = IDEAgentCheckpointBlobs(store: store, projectRoot: root.path)
            for run in IDEAgentSavedTranscript.decode(snapshot.host).checkpoints { blobs.removeRun(run.id) }
        }
        IDEAgentToolOutputs(store: store, projectRoot: root.path, conversationID: id).removeConversation()
        IDEACPConversationServer.removeArchive(store: store, projectRoot: root.path, conversationID: id)
        try? FileManager.default.removeItem(at: store.archiveMarker(id, root: root.path))
        store.delete(id, projectRoot: root.path)
        refreshHistory()
    }

    /// Settings ▸ Agent ▸ Clear History: every saved conversation of this project.
    func clearHistory() {
        guard let store, let root = host?.agentProjectRoot else {
            return
        }
        store.deleteAll(projectRoot: root.path)
        IDEAgentCheckpointBlobs(store: store, projectRoot: root.path).removeAll()
        IDEAgentToolOutputs(store: store, projectRoot: root.path, conversationID: UUID()).removeAll()
        IDEACPConversationServer.removeAll(store: store, projectRoot: root.path)
        archivedThreads = []
        promptHistory()?.clear()
        history = []
    }

    // MARK: - Chats

    /// A new, empty chat, selected.
    @discardableResult
    func addConversation(selecting: Bool = true) -> IDEAgentConversation {
        let created = IDEAgentConversation(
            settings: settings, store: store, appPermissionsFile: appPermissionsFile, clientFactory: clientFactory)
        created.modelChoice = newChatChoice
        wire(created)
        conversations.append(created)
        if selecting { select(created.id) } else { layoutChanged() }
        didRestore = true
        return created
    }

    // MARK: - Schedules

    /// A chat for one run of a schedule, beside the others and not selected, set up as the schedule says.
    private func scheduledChat(_ schedule: IDEAgentSchedule, title: String) -> IDEAgentConversation {
        let chat = addConversation(selecting: false)
        if let choice = schedule.modelChoice { chat.modelChoice = choice }
        if let binding = schedule.binding { chat.bindProvider(binding) }
        chat.setMode(schedule.mode)
        chat.rename(title)
        return chat
    }

    /// Starts one run of `schedule`. Nil (and no chat left behind) when the send did not start.
    func startScheduledRun(_ schedule: IDEAgentSchedule, at date: Date) -> IDEAgentConversation? {
        let chat = scheduledChat(schedule, title: "\(schedule.name) · \(IDEAgentScheduler.describe(date))")
        chat.submit(text: schedule.prompt)
        guard chat.isRunning else {
            close(chat.id, undoable: false)
            return nil
        }
        return chat
    }

    /// A run that fell due while the project was not open: its prompt waits in a chat of its own, and sending it
    /// is the run. Never sent on its own, since edits apply without asking.
    func offerMissedScheduledRun(_ schedule: IDEAgentSchedule, due: Date) {
        let chat = scheduledChat(schedule, title: "\(schedule.name) · missed")
        chat.appendNotice("“\(schedule.name)” was due \(IDEAgentScheduler.describe(due)), while this project was not open. Send the message below to run it now.")
        chat.draft = schedule.prompt
        onNotify?(chat.id, "Scheduled prompt “\(schedule.name)” was missed", "Open the chat to run it now.", .warning)
    }

    /// Points the visible chat at an agent. A chat that already has a transcript is left
    /// alone, including while it is running, and another chat takes the new agent. That chat
    /// continues the idle one: its conversation goes with the first message (`carriedTurns`).
    /// A panel pinned to a chat passes it as `pinned` and `show` to move its own view to another chat, so the
    /// project's selection stays where its window left it.
    func selectProvider(
        _ binding: IDEACPBinding, in pinned: IDEAgentConversation? = nil, show: ((IDEAgentConversation) -> Void)? = nil
    ) {
        let defaultID = settings.agentIDForNewChats(in: projectRoot)
        let current = providerRef(shown(pinned))
        let effect = IDEACPProviderSwitch.plan(
            selected: current, chats: conversations.map(providerRef), target: binding, defaultID: defaultID)
        switch effect {
        case .stay:
            return
        case .rebind(let id):
            conversations.first { $0.id == id }?.bindProvider(binding)
        case let .open(keeping, existing, previousIsRunning):
            let previous = conversations.first { $0.id == keeping }
            let previousName = providerName(previous?.resolvedACPAgentID)
            let nextName = providerName(binding.agentID)
            // An idle chat's conversation goes along (`docs/harness/agent-harness-10.md`, phase 3), with what it
            // was itself carrying if nothing was sent yet; a running one is still writing it, so nothing goes.
            let carried = previousIsRunning
                ? [] : previous.map { $0.carriedTurns + IDEACPHandoff.turns(from: $0.entries) } ?? []
            let destination: IDEAgentConversation
            let isNew: Bool
            if let existing, let found = conversations.first(where: { $0.id == existing }) {
                destination = found
                isNew = false
                if let show { show(found) } else { select(found.id) }
            } else {
                destination = addConversation(selecting: show == nil)
                destination.bindProvider(binding)
                isNew = true
                show?(destination)
            }
            destination.carriedTurns = carried
            // A reused empty chat stays empty unless it now carries something to say.
            if isNew || !carried.isEmpty {
                destination.appendNotice(IDEACPHandoff.switchNotice(
                    next: nextName, previous: previousName, title: previous?.title, carries: !carried.isEmpty))
            }
            if previousIsRunning {
                previous?.appendNotice("Still running on \(previousName). Switching agents did not stop it.")
            }
        }
    }

    /// Pins chats that already have a transcript to the agent they resolve to now, so changing
    /// the default does not move them.
    func freezeUnpinnedTranscripts() {
        let defaultID = settings.agentIDForNewChats(in: projectRoot)
        for conversation in conversations where conversation.modelChoice == nil && conversation.acpPin == nil && !conversation.isEmpty {
            conversation.acpPin = IDEACPBinding(agentID: conversation.resolvedACPAgentID ?? defaultID)
        }
    }

    private func providerRef(_ conversation: IDEAgentConversation) -> IDEACPChatRef {
        IDEACPChatRef(
            id: conversation.id, isEmpty: conversation.isEmpty, isRunning: conversation.isRunning,
            pin: conversation.acpPin, hasModelChoice: conversation.modelChoice != nil,
            modelACPAgentID: conversation.modelChoice?.acpAgentID)
    }

    private func providerName(_ agentID: UUID?) -> String {
        guard let agentID else {
            return "Umbra Native"
        }
        return settings.acpAgents.first { $0.id == agentID }?.displayName ?? "the previous agent"
    }

    func select(_ id: UUID) {
        guard let conversation = conversations.first(where: { $0.id == id }) else {
            return
        }
        selectedID = id
        conversation.isUnread = false
        loadPendingIfNeeded(conversation)
        layoutChanged()
    }

    /// Whether the user can see this chat right now: the window is active, the panel is open, and it is the chat shown.
    func isInView(_ conversation: IDEAgentConversation) -> Bool {
        if conversation.id == selectedID, isPanelVisible || isShownInAIMode, isUserWatching?() ?? true { return true }
        // Another window's panel pinned to this chat shows it whichever chat is selected here.
        return isPresentedElsewhere?(conversation.id) ?? false
    }

    private func notify(_ attention: IDEAgentConversation.Attention, from conversation: IDEAgentConversation) {
        guard !isInView(conversation) else {
            return
        }
        switch attention {
        case .needsYou(let what):
            onNotify?(conversation.id, "“\(conversation.title)” needs you", what, .warning)
        case let .finished(ending, summary):
            switch ending {
            case .completed:
                onNotify?(conversation.id, "“\(conversation.title)” finished", summary.isEmpty ? nil : summary, .success)
            case .stopped:
                break
            default:
                let reason = IDEAgentToolSummary.endingMessage(ending, iterationLimit: settings.iterationCap)?.text
                onNotify?(conversation.id, "“\(conversation.title)” stopped", reason, .error)
            }
        }
    }

    private func layoutChanged() {
        if !layoutNotificationsSuspended { onLayoutChanged?() }
    }

    /// Runs `body` without telling the window its layout changed, for restoring one.
    func withoutLayoutNotifications(_ body: () -> Void) {
        layoutNotificationsSuspended = true
        defer { layoutNotificationsSuspended = false }
        body()
    }

    /// ⌃Tab and ⌃⇧Tab: the next or previous chat, wrapping around.
    func selectNeighbor(_ step: Int) {
        guard conversations.count > 1, let index = conversations.firstIndex(where: { $0.id == selectedID }) else {
            return
        }
        select(conversations[(index + step + conversations.count) % conversations.count].id)
    }

    // MARK: - Toasts

    /// The message at the bottom of the panel (`IDEAgentToastLane`).
    private(set) var toast: IDEAgentToast?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// Shows `toast` in place of the one showing, for its timeout.
    func showToast(_ toast: IDEAgentToast) {
        toastTask?.cancel()
        self.toast = toast
        let id = toast.id
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: toast.timeout)
            // Not while the user has a decision to make: the toast is hidden then, and would expire unseen.
            while !Task.isCancelled, self?.selected.pendingDecision != nil {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled else {
                return
            }
            self?.dismissToast(id)
        }
    }

    /// Hides the toast if it is still `id` (a newer one is left alone).
    func dismissToast(_ id: UUID) {
        guard toast?.id == id else {
            return
        }
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    // MARK: - Closing, with Undo

    /// How long a closed chat can be brought back.
    @ObservationIgnored var closeUndoWindow: Duration = .seconds(8)

    /// Chats closed by one action, kept (stopped, sessions still held) until the undo window passes.
    private struct ClosedGroup {
        let id = UUID()
        /// Each chat with the index it had, in ascending index order.
        var members: [(conversation: IDEAgentConversation, index: Int)]
        var releaseTask: Task<Void, Never>?
        /// The toast that offers Undo, hidden when the group is released.
        var toastID: UUID?
    }

    @ObservationIgnored private var closedGroup: ClosedGroup?

    /// The chats that a toast's Undo would bring back, for tests.
    var pendingCloseForTesting: [UUID] { closedGroup?.members.map(\.conversation.id) ?? [] }

    /// Closes a chat, stopping its run. The last chat is emptied instead, so there is always one (no undo).
    /// Otherwise a toast offers Undo for `closeUndoWindow`, unless `undoable` is false (a chat whose saved
    /// conversation is being deleted, a scheduled run that did not start), which ends it at once.
    func close(_ id: UUID, undoable: Bool = true) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else {
            return
        }
        guard !conversations[index].changingWorktree else { return }
        guard conversations.count > 1 else {
            conversations[0].reset()
            conversations[0].leaveCheckout()
            return
        }
        guard undoable else {
            let closed = conversations.remove(at: index)
            closed.teardown()
            if selectedID == id { select(conversations[min(index, conversations.count - 1)].id) } else { layoutChanged() }
            return
        }
        closeGroup([id])
    }

    func closeOthers(keeping id: UUID) {
        guard conversations.contains(where: { $0.id == id }) else {
            return
        }
        closeGroup(conversations.filter { $0.id != id && !$0.changingWorktree }.map(\.id))
        select(id)
    }

    private func closeGroup(_ ids: [UUID]) {
        let wanted = Set(ids)
        let members = conversations.enumerated()
            .filter { wanted.contains($0.element.id) }
            .map { (conversation: $0.element, index: $0.offset) }
        guard !members.isEmpty, members.count < conversations.count else {
            return
        }
        // Only the latest close can be undone: an earlier one is finished now.
        releaseClosed()
        let selectedIndex = conversations.firstIndex { $0.id == selectedID } ?? 0
        let selectionClosed = wanted.contains(selectedID)
        conversations.removeAll { wanted.contains($0.id) }
        for member in members { member.conversation.stopForClose() }
        var group = ClosedGroup(members: members)
        let groupID = group.id
        let window = closeUndoWindow
        group.releaseTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled, let self, self.closedGroup?.id == groupID else {
                return
            }
            self.releaseClosed()
        }
        closedGroup = group
        if selectionClosed {
            let before = members.filter { $0.index < selectedIndex }.count
            select(conversations[min(selectedIndex - before, conversations.count - 1)].id)
        } else {
            layoutChanged()
        }
        let title = members.count == 1 ? "Closed “\(members[0].conversation.title)”" : "Closed \(members.count) chats"
        let toast = IDEAgentToast(
            title: title, timeout: window,
            action: .init(label: "Undo") { [weak self] in self?.undoClose() })
        closedGroup?.toastID = toast.id
        showToast(toast)
    }

    /// Brings back the chats the latest close removed, at the places they had, and selects the first of them.
    func undoClose() {
        guard let group = closedGroup else {
            return
        }
        group.releaseTask?.cancel()
        closedGroup = nil
        for member in group.members {
            conversations.insert(member.conversation, at: min(member.index, conversations.count))
        }
        if let toastID = group.toastID { dismissToast(toastID) }
        if let first = group.members.first { select(first.conversation.id) }
    }

    /// Ends the chats waiting in the undo window if one of them shows the saved conversation `conversationID`.
    private func releaseClosed(holding conversationID: UUID) {
        if closedGroup?.members.contains(where: { $0.conversation.conversationID == conversationID }) == true {
            releaseClosed()
        }
    }

    /// Ends the chats waiting in the undo window now: on a newer close, on window close, and when it passes.
    private func releaseClosed() {
        guard let group = closedGroup else {
            return
        }
        closedGroup = nil
        group.releaseTask?.cancel()
        if let toastID = group.toastID { dismissToast(toastID) }
        for member in group.members { member.conversation.release() }
    }

    /// A new chat that starts from another's conversation, up to before the message `entryID` (all of it if `nil`).
    @discardableResult
    func fork(_ id: UUID, before entryID: UUID? = nil, selecting: Bool = true) async -> IDEAgentConversation? {
        guard let source = conversations.first(where: { $0.id == id }) else {
            return nil
        }
        loadPendingIfNeeded(source)
        guard let state = await source.forkState(before: entryID) else {
            return nil
        }
        let created = addConversation(selecting: selecting)
        if source.isACPConversation {
            // A fork stays on its agent; it starts a new session there.
            created.modelChoice = source.modelChoice
            created.bindProvider(IDEACPBinding(agentID: source.resolvedACPAgentID))
        }
        created.adoptFork(entries: state.entries, items: state.items, title: state.title, archive: source.conversationArchive,
                          repositories: source.repositoryScope?.repositories ?? [])
        return created
    }

    /// This project's prompt history: on disk beside its conversations when there is a store, else in memory.
    func promptHistory() -> IDEAgentPromptHistory? {
        guard let root = host?.agentProjectRoot else {
            return nil
        }
        let key = root.standardizedFileURL.path
        if let existing = promptHistories[key] {
            return existing
        }
        let file = store.map { $0.projectDirectory(for: root.path).appendingPathComponent("prompts.jsonl") }
        let created = IDEAgentPromptHistory(file: file)
        promptHistories[key] = created
        return created
    }

    /// This project's stashed drafts, beside its prompt history.
    func promptStash() -> IDEAgentPromptStash? {
        guard let root = host?.agentProjectRoot else {
            return nil
        }
        let key = root.standardizedFileURL.path
        if let existing = promptStashes[key] {
            return existing
        }
        let file = store.map { $0.projectDirectory(for: root.path).appendingPathComponent("stash.json") }
        let created = IDEAgentPromptStash(file: file)
        promptStashes[key] = created
        return created
    }

    /// ⌃S: puts the shown chat's draft and its images aside and empties the field.
    func stashDraft(in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        guard let stash = promptStash(),
              stash.add(text: chat.draft, images: chat.pendingImages) != nil
        else { return }
        chat.draft = ""
        chat.pendingImages = []
        chat.promptRecall.reset()
    }

    /// Brings a stashed draft back into the field. What the field held is stashed first, so nothing is lost.
    func restoreStashed(_ id: UUID, in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        guard let stash = promptStash() else {
            return
        }
        let current = (text: chat.draft, images: chat.pendingImages)
        guard let restored = stash.take(id) else {
            return
        }
        stash.add(text: current.text, images: current.images)
        chat.draft = restored.text
        chat.pendingImages = restored.images
        chat.promptRecall.reset()
        composerFocusRequest += 1
    }

    /// ↑ (`-1`) and ↓ (`1`) in the message field: the text to show, or `nil` for none.
    func recallPrompt(_ direction: Int, in pinned: IDEAgentConversation? = nil) -> String? {
        let chat = shown(pinned)
        let prompts = promptHistory()?.prompts ?? []
        return direction < 0
            ? chat.promptRecall.previous(current: chat.draft, in: prompts)
            : chat.promptRecall.next(in: prompts)
    }

    func rename(_ id: UUID, to name: String) {
        conversations.first { $0.id == id }?.rename(name)
    }

    /// Reads a restored tab from disk the first time it is shown. One that is gone becomes an empty chat.
    private func loadPendingIfNeeded(_ conversation: IDEAgentConversation) {
        guard let pending = conversation.pendingLoadID else {
            return
        }
        guard let store, let root = host?.agentProjectRoot, let snapshot = store.load(pending, projectRoot: root.path) else {
            conversation.dropPending()
            return
        }
        conversation.load(snapshot)
    }

    /// Brings back the chats a window had open: each tab shows its saved conversation, and only the
    /// selected one is read now. Conversations that are no longer saved are skipped.
    func restoreTabs(_ ids: [UUID], selected selectedConversation: UUID?) {
        guard !didRestore, selected.isEmpty else {
            return
        }
        refreshHistory()
        let titles = Dictionary(history.map { ($0.id, $0.title) }) { first, _ in first }
        let saved = ids.filter { id in
            guard let root = projectRoot?.path, titles[id] != nil else { return false }
            return IDEAIProjectThreads.shared.address(root: root, session: id, excluding: self) == nil
        }
        guard !saved.isEmpty else {
            return
        }
        didRestore = true
        for (position, id) in saved.enumerated() {
            let conversation = position == 0 ? conversations[0] : addConversation()
            conversation.showPending(id: id, title: titles[id] ?? "New Chat")
        }
        let target = conversations.first { $0.conversationID == selectedConversation } ?? conversations[0]
        select(target.id)
    }

    /// What a window session keeps of the tabs: the saved conversations they show, and the selected one.
    var restorableTabs: (ids: [UUID], selected: UUID?) {
        let saved = Set(history.map(\.id))
        let open = conversations.filter { $0.pendingLoadID != nil || saved.contains($0.conversationID) }
        return (open.map(\.conversationID), open.contains { $0.id == selectedID } ? selected.conversationID : nil)
    }

    // MARK: - Selected conversation

    var entries: [IDEAgentEntry] { selected.entries }
    /// How many entries the transcript has; unlike `entries` it does not change while the newest one grows.
    var entryCount: Int { selected.entryCount }
    var isRunning: Bool { selected.isRunning }
    var status: String? { selected.status }
    var usage: TokenUsage { selected.usage }
    var cost: Double? { selected.cost }
    var todos: [TodoItem] { selected.todos }
    var conversationID: UUID { selected.conversationID }
    var canSend: Bool { selected.canSend }
    var currentSessionForTesting: AgentSession? { selected.currentSessionForTesting }

    var draft: String {
        get { selected.draft }
        set { selected.draft = newValue }
    }

    func send() { selected.send() }

    /// Tries the last send again after a network failure. The message is not added a second time.
    func retry() { selected.retry() }

    /// Carries on with a run the app was closed in the middle of, from its last saved step.
    func resume() { selected.resume() }

    func stop() { selected.stop() }
    func retryNow() { selected.retryNow() }

    /// Stops the subagent started by one `task`/`explore` call and leaves the rest of the run going.
    func stopSubagentCall(callID: String) { selected.stopSubagentsForCall(callID) }

    func handle(_ event: AgentEvent) { selected.handle(event) }

    func decide(callID: String, _ decision: ApprovalDecision) { selected.decide(callID: callID, decision) }

    func answer(callID: String, text: String?) { selected.answer(callID: callID, text: text) }
    func answerElicitation(callID: String, text: String?) { selected.answerElicitation(callID: callID, text: text) }

    func showDiff(for change: IDEAgentFileChange) { selected.showDiff(for: change) }

    func revert(entryID: UUID) { selected.revert(entryID: entryID) }

    var mode: PermissionMode { selected.mode }

    /// A new chat tab (an empty one is reused). The conversation being left stays in the history.
    func newConversation() {
        if selected.isEmpty && !selected.isRunning {
            didRestore = true
            return
        }
        addConversation()
    }

    /// Empties the shown chat in place, keeping its tab.
    func clear(in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        guard !chat.changingWorktree else { return }
        chat.reset()
        didRestore = true
    }
}
