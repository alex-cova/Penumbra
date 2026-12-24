import AgentKit
import Foundation
import GitIntelligence
import JavaIntelligence
import LocalModelStore
import Observation

/// One conversation: the transcript the panel shows, and the `AgentSession` behind it.
///
/// Streaming text is coalesced (flushed about every 50 ms) so a fast model doesn't re-render the
/// transcript per token. Everything the agent touches in the window goes through `IDEAgentHost`,
/// held weakly, so a running session never keeps the window alive; `teardown()` ends it.
/// `IDEAgentController` owns the window's conversations and what they share.
@MainActor
@Observable
final class IDEAgentConversation: Identifiable {
    static let flushInterval: Duration = .milliseconds(50)

    private(set) var entries: [IDEAgentEntry] = [] {
        didSet { noteEntriesShape() }
    }
    /// What the panel's own body needs to know about the transcript. `entries` changes on every streamed flush
    /// (the newest message grows), and a view that reads it is evaluated again each time; these change only when
    /// an entry is added, removed or replaced, and `noteEntriesShape` writes each only when it differs, because
    /// a write is what evaluates their readers again. Views that draw the text read `entries`.
    private(set) var entryCount = 0
    private var firstPromptTitle: String?
    private(set) var lastEntryID: UUID?
    /// Whether any entry is a command tool's call (`IDEAgentTranscriptRows.isCommandTool`), for the header's button.
    private(set) var hasCommandEntries = false

    /// The change cards and the latest reply's first lines (`IDEAgentTranscriptChanges`), for views beside the
    /// transcript. Written only when it differs.
    private(set) var transcriptChanges = IDEAgentTranscriptChanges()
    /// Which files the transcript's edits name, shared with the rows (`IDEAgentTranscriptRows.make`).
    @ObservationIgnored let editedPaths = IDEAgentEditedPaths()

    private func noteEntriesShape() {
        let entries = entries
        let changes = IDEAgentTranscriptChanges.make(entries, paths: editedPaths)
        if changes != transcriptChanges { transcriptChanges = changes }
        let count = entries.count
        let lastID = entries.last?.id
        guard count != entryCount || lastID != lastEntryID else {
            return
        }
        let promptTitle = entries.first(where: { $0.kind == .user }).map { Self.title(fromMessage: $0.text) }
        if firstPromptTitle != promptTitle { firstPromptTitle = promptTitle }
        entryCount = count
        lastEntryID = lastID
        editedPaths.trim(toEntryCount: count)
        let hasCommands = entries.contains { entry in
            if case .toolCall(let name) = entry.kind { IDEAgentTranscriptRows.isCommandTool(name) } else { false }
        }
        if hasCommands != hasCommandEntries { hasCommandEntries = hasCommands }
    }
    private(set) var liveChanges: [IDEAgentFileChange] = []
    private(set) var changeScanLimited = false
    private(set) var sharedCheckoutDuringRun = false
    @ObservationIgnored var onRunStarted: (() -> Void)?
    private(set) var runningChildren: [AgentSession.ChildInfo] = []
    private(set) var runningChildCalls: [String: String] = [:]
    /// The chat's helper agents, native and external, each shown on a row of its parent's transcript.
    private(set) var subagents = IDEAgentSubagents()
    /// The helper agent whose transcript the panel shows instead of the chat's; nil shows the chat.
    var openSubagentID: String?
    /// Every command Umbra started for this chat, apart from the cards that show them.
    let jobs = IDEAgentJobs()
    /// Stop was pressed on children that outlived their turn, and some have yet to end.
    private(set) var isStoppingSubagents = false
    private(set) var stoppableTerminalCalls: Set<String> = []
    private(set) var runStartedAt: Date?
    struct RecentRun: Identifiable, Codable, Sendable {
        let id: UUID
        let conversationID: UUID
        let promptID: UUID?
        let title: String
        let provider: String
        let outcome: String
        let finishedAt: Date
    }
    private(set) var receiptID = UUID()

    // An in-flight checkpoint is read only after interruption. A clean finish replaces
    // this provisional receipt under the same ID, including on repeated step saves.
    private func receipts(outcome: String, at date: Date) -> [RecentRun] {
        let prompt = entries.last { $0.kind == .user }
        let run = RecentRun(id: receiptID, conversationID: conversationID, promptID: prompt?.id,
                            title: Self.firstLine(of: prompt?.text ?? title, limit: 200),
                            provider: activityProvider, outcome: outcome, finishedAt: date)
        return [run] + recentRuns.prefix(7)
    }

    private(set) var recentRuns: [RecentRun] = []
    private(set) var isRunning = false {
        // A wait to retry belongs to a run; however the run ended, it is over.
        didSet {
            if isRunning {
                if !oldValue {
                    receiptID = UUID()
                    runStartedAt = Date()
                    activityOutcome = "Finished"
                    changeScanLimited = false
                    sharedCheckoutDuringRun = false
                    onRunStarted?()
                }
                return
            }
            liveChanges = []
            runningChildren = []
            runningChildCalls = [:]
            stoppableTerminalCalls = []
            if retryState != nil { retryState = nil }
            if oldValue {
                let now = Date()
                lastActivity = now
                recentRuns = receipts(outcome: activityOutcome, at: now)
            }
        }
    }
    /// What the run is doing right now, for the panel's status line.
    private(set) var status: String?
    private(set) var usage = TokenUsage()
    /// Tokens by the model id that produced them, so a mixed run can report what the helper kept
    /// off the hosted model. The keys are bare model ids (no provider prefix).
    private(set) var usageByModel: [String: TokenUsage] = [:]
    /// Estimated dollars for the conversation, or `nil` when any priced turn had no known price (a
    /// model the price table doesn't list). Helper-model turns are priced at 0, so they never
    /// clear the estimate on their own.
    private(set) var cost: Double? = 0
    /// The model's checklist (`todo`), shown above the transcript.
    private(set) var todos: [TodoItem] = []
    /// Whether the next message takes the Browser tab's open notes with it. The chip's ✕ turns it off for
    /// that message only.
    var attachesBrowserNotes = true
    var draft = ""
    /// Images waiting in the composer to go with the next message. Shown as removable thumbnail
    /// chips; saved beside the session when the message is sent.
    var pendingImages: [IDEAttachedImage] = []
    /// What the agent may do without asking, in this chat. New chats start from the setting.
    private(set) var mode: PermissionMode
    /// The saved session's identity. It changes when the conversation is reset or another is loaded.
    private(set) var conversationID = UUID()
    /// What names this conversation's tab: stable for as long as the tab exists.
    nonisolated let id = UUID()
    /// A name the user gave the tab; without one it is the first message.
    var customTitle: String?
    /// A reply finished while the tab was in the background.
    var isUnread = false
    /// A saved conversation this tab shows but has not read from disk yet (restored tabs load when selected).
    private(set) var pendingLoadID: UUID?
    private var summaryTitle: String?
    /// The run is waiting for the user: an approval or a question is open.
    private(set) var isAwaitingUser = false
    /// Tokens the conversation takes in the model's window, as the provider last reported them (or as
    /// compaction left them). `nil` until a turn has reported, e.g. in a chat just restored.
    private(set) var contextTokens: Int?
    /// `/compact` is summarizing the conversation.
    private(set) var isCompacting = false

    /// A message written while a run was going, waiting for the model's next turn.
    struct QueuedMessage: Identifiable, Equatable {
        let id = UUID()
        var text: String
    }

    /// Messages written during a run, in order. The model sees them on its next turn (or, if the run
    /// ends first, they go as the next message); stopping the run puts them back in the field.
    private(set) var queue: [QueuedMessage] = []
    @ObservationIgnored private var lastEnding: RunEnding?
    /// Stop was pressed; a run that has not started streaming yet ends instead of starting.
    @ObservationIgnored private var stopRequested = false
    /// Commands the user ran with `!`, with their output, to go with the next message.
    @ObservationIgnored private var shellContext: [String] = []
    @ObservationIgnored private var shellTask: Task<Void, Never>?

    let settings: IDEAgentSettings

    /// The model this chat was given in AI mode; `nil` follows the global agent settings (the docked
    /// panel's behavior). Saved with the chat. Changing it starts a new session on the next send,
    /// which keeps the conversation.
    var modelChoice: IDEAIModelChoice?
    var delegation: IDEAgentDelegation?
    /// A worktree checkout this chat is bound to; `nil` means the window's project root. Saved in the
    /// chat. `PathJail` keeps the agent inside it, so a worktree chat never touches the main tree.
    var rootOverride: URL? {
        didSet { if oldValue != rootOverride { agentWorkspace = nil } }
    }

    func waitForWorker() async { await runTask?.value }
    var changingWorktree = false
    // A requested isolated checkout must never silently fall back to the main tree.
    var worktreeSetupFailed = false

    /// Returns this chat to the window's project folder (a fresh thread). The worktree, if any, stays on disk.
    func leaveCheckout() {
        rootOverride = nil
        worktreeSetupFailed = false
    }

    var hasFailedRun: Bool { activityOutcome.hasPrefix("Failed") }

    var effectiveRoot: URL? {
        guard !changingWorktree, !worktreeSetupFailed else { return nil }
        if delegation?.archived == true {
            return nil
        }
        return rootOverride ?? host?.agentProjectRoot
    }

    func archiveWorker(_ report: String) {
        delegation?.archived = true
        rootOverride = nil
        appendNotice(report + " This worker is archived.")
        resave()
    }
    /// Builds the client for a chat that has its own choice. The factory given at creation serves the
    /// chats that follow the settings, so existing callers and tests are unchanged.
    @ObservationIgnored var choiceClientFactory: @MainActor (IDEAgentSettings, IDEAIModelChoice) throws -> any LLMClient = { settings, choice in
        try settings.makeClient(for: choice)
    }
    /// Resolves the helper child client for `/local` and other direct helper runs. Tests replace
    /// it with a scripted client; production resolves through the settings like `task` children do.
    @ObservationIgnored var helperClientFactory: @MainActor (IDEAgentSettings) throws -> ChildClient = { settings in
        try settings.clientFactory().childClient(for: "helper")
    }

    /// What this chat uses now: its own choice, else the global settings.
    var effectiveChoice: IDEAIModelChoice {
        if let modelChoice {
            return modelChoice
        }
        var choice = settings.currentChoice
        // A pin is this chat's agent. The global default stays on `currentChoice` for chats
        // that have not chosen one, and must not leak onto a chat bound to Umbra Native.
        if let acpPin { choice.acpAgentID = acpPin.agentID }
        return choice
    }

    /// Set once this chat has chosen an agent, so a later default does not move its transcript.
    /// Nil means the chat still follows the workspace or global default.
    var acpPin: IDEACPBinding?
    /// What the header shows for the ACP process of this chat.
    private(set) var acpLiveState: IDEACPLiveState = .idle

    /// The external agent driving this chat, when it has one and may run it.
    private var acpDefinition: IDEACPDefinition? {
        guard let id = resolvedACPAgentID else {
            return nil
        }
        return settings.acpAgent(id: id)
    }

    /// The agent this chat resolves to, including one that is not allowed yet.
    var resolvedACPAgentID: UUID? {
        IDEACPBindingResolver.agentID(
            pin: acpPin, modelChoice: modelChoice,
            defaultID: settings.agentIDForNewChats(in: host?.agentProjectRoot))
    }

    /// Why a resolved agent cannot run, or nil when this chat uses Umbra Native or a runnable agent.
    var acpUnavailableReason: String? {
        guard let id = resolvedACPAgentID else {
            return nil
        }
        guard let agent = settings.acpAgents.first(where: { $0.id == id }) else {
            return "The selected agent is no longer configured."
        }
        if !agent.isEnabled {
            return "\(agent.displayName) is disabled. Enable it in Agent Settings."
        }
        if !settings.acpAllowedAgentIDs.contains(id) {
            return "Allow \(agent.displayName) before sending. That starts its program on this Mac."
        }
        return nil
    }

    @ObservationIgnored weak var host: (any IDEAgentHost)?
    /// Shared by the window's chats; `nil` when there is only ever one.
    @ObservationIgnored var fileClaims: IDEAgentFileClaims?
    /// The window's commands and skills; the model is offered the skills.
    @ObservationIgnored var commandCatalog: IDEAgentCommandCatalog?
    /// The window's MCP servers; their tools join the tool list.
    @ObservationIgnored var mcp: IDEMCPManager?
    /// Waiting for a server to answer `/mcp__…`, so a second Return does not ask again.
    @ObservationIgnored var isPreparingMCPPrompt = false
    /// Called when a run ends, with whether it ended.
    @ObservationIgnored var onRunFinished: (() -> Void)?
    /// Called when the chat has something the user may want to know about while looking elsewhere.
    @ObservationIgnored var onAttention: ((Attention) -> Void)?

    enum Attention: Equatable {
        /// The run needs an approval, an answer or a decision on a plan; the text says what.
        case needsYou(String)
        /// The run ended.
        case finished(RunEnding, summary: String)
    }
    /// Called after the conversation was saved, so the window's history list can refresh.
    @ObservationIgnored var onPersisted: (() -> Void)?
    /// Called when a message is about to be sent, before it is added to the transcript.
    @ObservationIgnored var willSend: (() -> Void)?
    @ObservationIgnored private var session: AgentSession?
    @ObservationIgnored private var localSession: AgentSession?
    @ObservationIgnored private var sessionFingerprint: String?
    // ACP backend (plan steps 5-6): an external agent presenting the same AgentEvent stream.
    @ObservationIgnored private var acpSession: ACPClientSession?
    @ObservationIgnored private var acpTransport: IDEACPTransport?
    /// The managed adapter version this chat's agent last started on, for the "now running X" note.
    @ObservationIgnored private var acpLaunchedVersion: String?
    /// The previous process's close and reap. The next launch awaits it so two agents
    /// for one chat are not alive together.
    @ObservationIgnored private var acpShutdown: Task<Void, Never>?
    @ObservationIgnored private var acpFingerprint: String?
    /// The v2 or v1-fallback notice was shown for this chat (not saved: a reopened chat says it again once).
    @ObservationIgnored private var acpExplainedProtocolVersion = false
    /// Header reads and config writes run one at a time. A refresh that started earlier
    /// must not overwrite a config change the user made after it.
    @ObservationIgnored private var acpHeaderTask: Task<Void, Never>?
    /// Bumped when the process is released, so a header read still in flight does not
    /// repopulate a chat that no longer has that session.
    @ObservationIgnored private var acpHeaderEpoch = 0
    @ObservationIgnored private var lastACPSessionID: String?
    /// Command and workspace the saved session id belongs to. Compared on the next connection.
    @ObservationIgnored private var acpLaunchFingerprint: String?
    /// Set once a restore or fresh-session notice has been shown for this process.
    @ObservationIgnored private var acpExplainedSessionID: String?
    @ObservationIgnored private var acpExplainedFreshSession = false
    /// A new external session replaced one that had a transcript: the next prompt carries the earlier
    /// messages (`ConversationHandoff`, `docs/harness/agent-harness-10.md`).
    @ObservationIgnored private var acpOwesHandoff = false
    /// What the user picked in the ACP model picker. It outlives the agent's session (`/clear`, a settings
    /// change or a lost process starts a new one on the agent's defaults) and goes back onto each new one.
    @ObservationIgnored private var acpChosen = IDEACPChosenSettings()
    /// This chat's external session was given the `read_conversation` MCP server (`IDEACPConversationServer`).
    @ObservationIgnored private var acpServesArchive = false
    /// The conversation of the chat this one continues on another agent (`IDEAgentController.selectProvider`),
    /// sent with the first message, whichever backend takes it. Not saved: the chat is empty until then.
    @ObservationIgnored var carriedTurns: [HandoffTurn] = []
    /// What a native session of this chat was handed (`nativeHandoff`), fixed when that session is made and
    /// saved with the chat: `read_conversation` reads it by the handoff's numbers. Empty when none happened.
    @ObservationIgnored private(set) var conversationArchive: [HandoffTurn] = []
    /// Initialize and session calls. A prompt itself is not limited by this.
    var acpRequestTimeout: Duration = .seconds(30)
    /// Unanswered permission cards are cancelled after this. Zero waits until Stop.
    var acpPermissionTimeout: Duration = .seconds(300)
    @ObservationIgnored private var pendingElicitations: [String: CheckedContinuation<String?, Never>] = [:]
    /// A subagent's plan waiting on a parent card: parent entry call id → the child's plan call id,
    /// which is what the session routes to the waiting child.
    @ObservationIgnored private var subagentPlanCalls: [String: String] = [:]
    /// Agent-advertised modes for the ACP header chip; empty for the built-in agent.
    private(set) var acpAvailableModes: [ACPSessionMode] = []
    private(set) var acpCurrentModeID: String?
    /// Agent-advertised config options. A select option can be changed; nothing is invented
    /// when the agent does not advertise one.
    private(set) var acpConfigOptions: [ACPConfigOption] = []
    /// Models the agent advertised in `models` (Kiro, Cursor). Empty when it sent none, or when it
    /// offers the model as a config option instead (Muse), so there is one model control, not two.
    private(set) var acpAvailableModels: [ACPSessionModel] = []
    private(set) var acpCurrentModelID: String?
    private(set) var acpAgentName: String?

    /// Options for the config chip: what neither the mode chip nor the model picker shows. A `mode` option is
    /// left out when the agent also sent `modes` (Muse sends both); the model, effort and speed options are in
    /// `IDEACPModelPicker`.
    var acpDisplayedConfigOptions: [ACPConfigOption] {
        let shown = Set([acpModelOption?.id, acpEffortOption?.id, acpSpeedOption?.id].compactMap { $0 })
        return acpConfigOptions.filter { option in
            if shown.contains(option.id) {
                return false
            }
            return acpAvailableModes.isEmpty || option.category != "mode"
        }
    }

    /// The model as a select config option, when the agent offers it that way instead of `models`.
    var acpModelOption: ACPConfigOption? {
        acpConfigOptions.first { $0.isModelOption && !$0.selectableChoices.isEmpty }
    }

    /// The agent's reasoning effort (`thought_level` in ACP; Kiro's `effortLevel`), when it advertised values
    /// for it. Nothing is offered for an agent that sent none, or for a model without levels.
    var acpEffortOption: ACPConfigOption? {
        acpConfigOptions.first { $0.isEffortOption && !$0.selectableChoices.isEmpty }
    }

    /// A speed switch the agent advertised (`fast`, `speed`…), for the picker's bolt.
    var acpSpeedOption: ACPConfigOption? {
        acpConfigOptions.first { $0.isSpeedOption && !$0.isEffortOption && !$0.isModelOption }
    }

    /// Whether the model picker has anything to show: models (either form), effort or speed.
    var acpHasModelControls: Bool {
        !acpAvailableModels.isEmpty || acpModelOption != nil || acpEffortOption != nil || acpSpeedOption != nil
    }

    /// Whether the composer shows the model picker: once the agent advertised choices, and before it has started
    /// (it reads "Model ›" then, and opening it starts the agent). An agent that started and offers none has no picker.
    var acpShowsModelPicker: Bool { acpHasModelControls || acpLiveState != .connected }

    /// The catalog's description of this chat's agent (sign-in, extensions, mode mapping). A row the
    /// user pointed at their own copy of the CLI is still that provider.
    private var acpProviderEntry: IDEACPAdapterEntry? { IDEACPAdapterCatalog.entry(presetID: acpDefinition?.presetID) }

    /// Whether this chat is driven by an external ACP agent (its own choice, else the one selected in Settings ▸ Agent).
    var isACPConversation: Bool { acpDefinition != nil }
    /// What only Umbra Native can do: `/compact`. Rewind and fork work for ACP chats through a new session.
    var supportsAgentKitOnlyFeatures: Bool { !isACPConversation }
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var pendingText = ""
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// Where the current model turn's entries begin, so a retried turn can drop them.
    @ObservationIgnored private var turnStart = 0
    /// The next run is a Retry of a send the provider never answered: drop that error once it starts.
    @ObservationIgnored private var dismissRetryError = false
    @ObservationIgnored private var currentRun: RunID?
    @ObservationIgnored private var pendingOutput: [String: String] = [:]
    /// Streamed text and command output of helper agents, applied with the chat's own on the next flush.
    @ObservationIgnored private var pendingChildEvents: [(id: String, event: AgentEvent)] = []
    /// Reads the external agent's child sessions, which outlive the runs that started them.
    @ObservationIgnored private var acpChildTask: Task<Void, Never>?
    @ObservationIgnored private var subagentStop: Task<Void, Never>?
    /// What the last save wrote, for a save made while closing, which cannot wait for the log.
    @ObservationIgnored private var lastSavedCheckpoints: [RunSnapshot] = []
    @ObservationIgnored private let clientFactory: @MainActor (IDEAgentSettings) throws -> any LLMClient
    @ObservationIgnored private let store: SessionStore?
    /// This chat's checkpoints. One for the life of the chat, so a new session (a settings change) keeps
    /// Revert for the runs before it; its originals also go to disk, so Revert survives a relaunch.
    @ObservationIgnored private var checkpointLog: CheckpointLog?
    /// Runs saved with the chat, put into the log when it is first needed.
    @ObservationIgnored private var restoredRuns: [RunSnapshot] = []
    /// Set while this chat reverts files, so Local History records those writes as reverts.
    @ObservationIgnored private let writeFlag = WriteSourceFlag()
    /// The workspace the session reads and writes through, kept so mentions read files the same way.
    @ObservationIgnored private var agentWorkspace: (any AgentWorkspace)?
    private(set) var repositoryScope: IDEAgentRepositoryScope?
    @ObservationIgnored private var repositoryGrants: [IDESecurityScopedAccess] = []
    /// The app-wide permission rules file; `nil` in tests, which must not read the user's own.
    @ObservationIgnored private let appPermissionsFile: URL?
    /// Which project hook blocks the user approved. Asked again when the block changes.
    @ObservationIgnored private let hookTrust = IDEAgentHookTrust()
    /// Rules that last as long as this chat ("Allow for this chat").
    @ObservationIgnored private var chatRules = PermissionRules()
    /// Where ↑ and ↓ are in the prompt history for this chat's field.
    @ObservationIgnored var promptRecall = IDEAgentPromptRecall()
    /// Rules for the run in progress: the tools a command or skill said it may use.
    @ObservationIgnored private var runRules = PermissionRules()
    /// Items of a conversation loaded from disk, handed to the session that is created for it.
    @ObservationIgnored private var restoredItems: [ConversationItem]?
    @ObservationIgnored private var restoredTodos: [TodoItem] = []
    /// Idle subagents loaded from disk, restored into the session when it is created.
    @ObservationIgnored private var restoredChildren: [ChildSnapshot] = []
    @ObservationIgnored private var createdAt = Date()

    /// The history as of the last step that left no tool call open, with how many transcript rows and which
    /// checkpoint runs went with it: what a save in the middle of a run writes, so it never holds a half step.
    @ObservationIgnored private var stepItems: [ConversationItem]?
    @ObservationIgnored private var stepEntryCount = 0
    @ObservationIgnored private var stepCheckpoints: [RunSnapshot] = []
    @ObservationIgnored private var stepSaveTask: Task<Void, Never>?
    @ObservationIgnored private var lastStepSave = Date.distantPast
    /// At most one save in the middle of a run per this long; a busy run would otherwise write the whole history every step.
    static let stepSaveInterval: TimeInterval = 2

    /// For tests that look at the live session's state (its checklist).
    var currentSessionForTesting: AgentSession? { session }

    /// Adds a row as a run would, for views tested without a model (a user message cannot come from `handle`).
    func appendEntryForTesting(_ entry: IDEAgentEntry) { entries.append(entry) }
    /// Lets a snapshot show a chat mid-run without a provider.
    func setRunningForTesting(_ running: Bool) { isRunning = running }
    /// For tests: how many history items the last finished step of the run in progress left.
    var finishedStepItemCountForTesting: Int? { stepItems?.count }

    private var iterationLimit: Int { settings.iterationCap }

    init(
        settings: IDEAgentSettings,
        store: SessionStore?,
        appPermissionsFile: URL? = nil,
        clientFactory: @escaping @MainActor (IDEAgentSettings) throws -> any LLMClient
    ) {
        self.settings = settings
        self.store = store
        self.appPermissionsFile = appPermissionsFile
        self.clientFactory = clientFactory
        self.mode = settings.mode
        jobs.onChange = { [weak self] in self?.saveJobChange() }
        jobs.currentPrompt = { [weak self] in self?.entries.last { $0.kind == .user }?.text ?? "" }
    }

    /// How full the model's window is, from 0 to 1; `nil` when the window or the use is not known.
    var contextFraction: Double? {
        guard let window = settings.contextWindow(for: effectiveChoice), window > 0, let contextTokens else {
            return nil
        }
        return min(1, Double(contextTokens) / Double(window))
    }

    var canSend: Bool {
        !changingWorktree && !worktreeSetupFailed && delegation?.archived != true && !isRunning && !isCompacting && hasConsent
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty)
    }

    /// Whether the current model sees attached images. Otherwise drops and pastes of image files
    /// keep the `@` mention path, with a notice saying why.
    var modelSeesImages: Bool {
        settings.clientFactory().supportsImages(for: effectiveChoice)
    }

    /// Whether what this chat sends may leave the Mac: the endpoint was accepted, or it runs on this Mac.
    /// A chat bound to an external agent skips that gate. Allow, and a disabled or missing agent, are
    /// reported by `acpUnavailableReason` so the send does not fall through to the native model.
    var hasConsent: Bool {
        if resolvedACPAgentID != nil {
            return true
        }
        return settings.hasAcceptedDisclosure(for: effectiveChoice.provider)
    }

    // MARK: - Sending

    func send() {
        guard canSend else {
            return
        }
        submit(text: draft.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Attaches prepared images to the next message. Only called when `modelSeesImages`; otherwise
    /// the drop keeps the `@` mention path.
    func attachImages(_ images: [IDEAttachedImage]) {
        pendingImages.append(contentsOf: images)
    }

    func removePendingImage(_ id: UUID) {
        pendingImages.removeAll { $0.id == id }
    }

    /// Pastes image data from the clipboard into the pending attachments. `true` when the data
    /// became a chip; `false` when the model cannot see images or the data is not an image.
    @discardableResult
    func pasteImage(_ data: Data) -> Bool {
        guard modelSeesImages,
              let prepared = IDEAttachedImage.prepare(data, filename: "paste.jpg")
        else { return false }
        attachImages([prepared])
        return true
    }

    /// Handles files dropped on (or picked for) the composer. Image files become pending
    /// attachments when the model sees them; every other file keeps the `@` mention path, with a
    /// notice saying why an image did not attach. Returns the text to insert for other files.
    func droppedFilesInsertion(_ urls: [URL]) -> String {
        let imageURLs = urls.filter { IDEAttachedImage.isImageFile($0) }
        let rest = urls.filter { !IDEAttachedImage.isImageFile($0) }
        if !imageURLs.isEmpty {
            if modelSeesImages {
                var attached: [IDEAttachedImage] = []
                for url in imageURLs {
                    guard let data = try? Data(contentsOf: url),
                          let prepared = IDEAttachedImage.prepare(data, filename: url.lastPathComponent)
                    else {
                        appendNotice("Could not attach \(url.lastPathComponent): the image is unreadable or too large.")
                        continue
                    }
                    attached.append(prepared)
                }
                attachImages(attached)
            } else {
                let names = imageURLs.map(\.lastPathComponent).joined(separator: ", ")
                let kept = imageURLs.count == 1
                    ? "so \(names) stays an @ mention"
                    : "so \(names) stay @ mentions"
                appendNotice("This model cannot see images, \(kept). Describe what they show in words, or switch to a vision model.")
            }
        }
        guard let root = effectiveRoot else {
            return ""
        }
        // Without a vision model the image files keep the `@` mention path too.
        let mentioned = modelSeesImages ? rest : urls
        return mentioned.map { IDEAgentMentionToken.format(path: IDEAgentMentionPath.relative($0, root: root)) }
            .joined(separator: " ") + (mentioned.isEmpty ? "" : " ")
    }

    /// Sends a message. The transcript shows `text`; the model gets `modelText` when it differs (a
    /// command's expansion, a skill's instructions), which the row offers as `detail`. `allowedTools` are
    /// permission rules for this run only. The draft is cleared once the message is on its way.
    func submit(text: String, modelText: String? = nil, allowedTools: [String] = [], mentionsInTextOnly: Bool = false) {
        guard !changingWorktree, !worktreeSetupFailed, !isRunning, !isCompacting, hasConsent, !text.isEmpty || !pendingImages.isEmpty, let host else {
            return
        }
        guard let root = effectiveRoot else {
            append(.init(kind: .error, text: "Open a project folder first; the agent works inside one."))
            return
        }
        pinProviderIfNeeded(root: root)
        if let reason = acpUnavailableReason {
            append(.init(kind: .error, text: reason))
            return
        }

        if repositoryScope != nil && isACPConversation {
            appendNotice("Choose a native model for linked folders.")
            return
        }
        willSend?()
        commandCatalog?.invalidate()
        promptRecall.reset()
        draft = ""
        // Images are claimed here so a second send cannot take them again.
        let images = modelSeesImages ? pendingImages : []
        pendingImages = []
        var entry = IDEAgentEntry(kind: .user, text: text)
        // What the model reads: the output of commands the user ran since the last message, then the message.
        let fullText = IDEAgentShellContext.prefix(for: shellContext) + (modelText ?? text)
        shellContext = []
        if fullText != text { entry.detail = fullText }
        if !images.isEmpty {
            entry.attachments.append(images.count == 1 ? "1 attached image" : "\(images.count) attached images")
        }
        append(entry)
        runRules = PermissionRules(allow: allowedTools.compactMap(PermissionRule.init(parsing:)))
        // The model sees the editor's state with the message; the transcript shows only the message.
        let context = delegation == nil ? host.agentEditorContext() : ""
        let body = fullText
        // A server's prompt may contain `@names` of its own; only what the user typed attaches anything.
        let mentionText = mentionsInTextOnly ? text : body
        let entryID = entry.id
        let message = OutgoingMessage(
            context: context, body: body, mentionText: mentionText, typed: text, entryID: entryID, root: root)
        if isACPConversation {
            openACPRun(root: root, host: host) { acp in
                await self.sendACP(message, to: acp)
            }
            return
        }
        openRun(root: root, host: host) { session in
            await self.sendLocal(message, images: images, session: session)
        }
    }

    /// Tries the send that failed because the provider could not be reached. The message is already in
    /// the transcript and in the history, so this does not add another copy of it.
    func retry() {
        guard !isRunning, !isCompacting, hasConsent, let host, let root = effectiveRoot else {
            return
        }
        guard entries.contains(where: \.canRetry) else {
            return
        }
        if repositoryScope != nil && isACPConversation {
            appendNotice("Choose a native model for linked folders.")
            return
        }
        willSend?()
        commandCatalog?.invalidate()
        promptRecall.reset()
        dismissRetryError = true
        if isACPConversation {
            // The message is already in the transcript; resend its text to the external agent.
            let last = entries.last { $0.kind == .user }
            let text = last?.text ?? ""
            openACPRun(root: root, host: host) { acp in await acp.send(prompt: self.acpPrompt(text, before: last?.id)) }
            return
        }
        openRun(root: root, host: host) { session in
            await session.retry()
        }
    }

    /// Carries on with a run the app was closed in the middle of. The saved history already holds its
    /// finished steps; the session tells the model what happened. Nothing is added to the transcript.
    func resume() {
        guard !isRunning, !isCompacting, hasConsent, !isACPConversation, let host, let root = effectiveRoot else {
            return
        }
        guard entries.contains(where: \.canResume) else {
            return
        }
        if repositoryScope != nil && isACPConversation {
            appendNotice("Choose a native model for linked folders.")
            return
        }
        willSend?()
        commandCatalog?.invalidate()
        promptRecall.reset()
        clearResume()
        openRun(root: root, host: host) { session in
            await session.resume()
        }
    }

    private func clearResume() {
        for index in entries.indices where entries[index].canResume { entries[index].canResume = false }
    }

    /// Makes the session, then runs `makeStream`. `nil` means Stop landed before anything was sent.
    private func openRun(
        root: URL, host: any IDEAgentHost,
        makeStream: @escaping @MainActor (AgentSession) async -> AsyncStream<AgentEvent>?
    ) {
        stopRequested = false
        isRunning = true
        status = "Thinking…"
        runTask = Task { [weak self] in
            guard let self else {
                return
            }
            let activeSession: AgentSession
            do {
                activeSession = try await self.currentSession(root: root, host: host)
            } catch {
                self.abandonRun(error: error.localizedDescription)
                return
            }
            // Loading an on-device model reads gigabytes; say so, and fail visibly rather than inside the first turn.
            if self.effectiveChoice.provider == .mlx, let model = self.settings.selectedMLXModel(id: self.effectiveChoice.model) {
                let models = IDELocalModelsStore.shared
                if models.loadedID != model.id {
                    self.status = "Loading \(LocalModelFormat.shortName(model.id))…"
                    await models.load(model)
                }
                if let error = models.loadError, models.loadedID != model.id {
                    self.abandonRun(error: error)
                    return
                }
            }
            // Whatever changed since the session was made (the mode, a rules file) applies to this run.
            await activeSession.setMode(self.mode)
            await activeSession.setRules(self.currentRules(root: root))
            // Stop pressed while the session was being made or a model loaded: end here, before anything is sent.
            if self.stopRequested {
                return self.endBeforeStarting()
            }
            guard let stream = await makeStream(activeSession) else {
                return self.endBeforeStarting()
            }
            if self.dismissRetryError {
                self.dismissRetryError = false
                if let index = self.entries.lastIndex(where: \.canRetry) { self.entries.remove(at: index) }
            }
            // A Stop that landed between the check above and the run starting.
            if self.stopRequested { await activeSession.stop() }
            await self.consume(stream, session: activeSession)
        }
    }

    // MARK: - ACP backend

    private func openACPRun(
        root: URL, host: any IDEAgentHost,
        makeStream: @escaping @MainActor (ACPClientSession) async -> AsyncStream<AgentEvent>?
    ) {
        guard repositoryScope == nil else { return }
        stopRequested = false
        isRunning = true
        status = "Thinking…"
        runTask = Task { [weak self] in
            guard let self else {
                return
            }
            let snapshotTask = Task.detached { IDEACPWorkspaceSnapshot.capture(root: root) }
            // An early start that is still connecting becomes this run's session.
            await self.acpPrepareTask?.value
            let active: ACPClientSession
            do {
                active = try await self.currentACPSession(root: root, host: host)
            } catch {
                snapshotTask.cancel()
                self.abandonRun(error: error.localizedDescription)
                return
            }
            let snapshot = await snapshotTask.value
            await active.setMode(self.mode)
            await active.setRules(self.currentRules(root: root))
            if self.stopRequested {
                return self.endBeforeStarting()
            }
            guard let stream = await makeStream(active) else {
                return self.endBeforeStarting()
            }
            if self.dismissRetryError {
                self.dismissRetryError = false
                if let index = self.entries.lastIndex(where: \.canRetry) { self.entries.remove(at: index) }
            }
            if self.stopRequested { await active.stop() }
            await self.consumeACP(stream, session: active, snapshot: snapshot, root: root)
        }
    }

    /// An early start of the agent (see `prepareACP`), which a send waits for instead of starting a second process.
    @ObservationIgnored private var acpPrepareTask: Task<Void, Never>?

    /// Starts the chosen agent and its session before the first message, so the model, effort and mode it
    /// advertises (Kiro's are only in its `session/new` answer) can be picked. Called when the user opens the
    /// model picker, never just because a chat is shown: each start is a process and, for Kiro, a saved
    /// "New Session". Nothing starts for an agent that was not allowed, a running chat, or one already started.
    func prepareACP() {
        guard repositoryScope == nil else { return }
        guard isACPConversation, acpSession == nil, acpPrepareTask == nil, !isRunning,
              acpLiveState != .connecting, acpLiveState != .connected,
              let host, let root = effectiveRoot
        else { return }
        acpPrepareTask = Task { [weak self] in
            guard let self else {
                return
            }
            defer { self.acpPrepareTask = nil }
            do {
                _ = try await self.currentACPSession(root: root, host: host)
            } catch {
                // The header's dot already says connecting failed or a sign-in is needed; this says why.
                self.appendNotice(IDEACPSecretScrubber.scrub(error.localizedDescription))
            }
        }
    }

    /// The status line while an external agent starts, set from the request it is waiting on (T3: startup
    /// phases come from real signals, never a timer). Only while a run shows a status; an early start from
    /// the model picker says nothing here.
    private func showStartupStep(_ step: IDEACPStartupStep) {
        guard isRunning else {
            return
        }
        status = step.status
    }

    private func currentACPSession(root: URL, host: any IDEAgentHost) async throws -> ACPClientSession {
        guard repositoryScope == nil else { throw ToolError("Linked folders require a native model.") }
        guard let definition = acpDefinition else {
            throw ACPError.agentError(JSONRPCError(code: -32_000, message: "No ACP agent is selected and allowed in Settings ▸ Agent."))
        }
        await subagentStop?.value
        // Asking for v2 is part of what a session is, so toggling it starts a new process; a v1 row's fingerprint is unchanged.
        let fingerprint = "\(definition.id.uuidString)|\(definition.command)|\(definition.args.joined(separator: " "))|\(root.path)"
            + (definition.useACPv2 ? "|v2" : "")
        if let acpSession, acpFingerprint == fingerprint, await acpSession.isConnected {
            return acpSession
        }
        // A session id belongs to one command and one workspace. Another launch must not load it.
        // A missing fingerprint is an older file: the id is still tried, and a stale load starts over.
        if let bound = acpLaunchFingerprint, bound != fingerprint { lastACPSessionID = nil }
        if let existing = acpFingerprint, existing != fingerprint { lastACPSessionID = nil }
        let previousSession = acpSession
        let previousTransport = acpTransport
        acpSession = nil
        acpTransport = nil
        acpFingerprint = nil
        await acpShutdown?.value
        acpShutdown = nil
        await previousSession?.close()
        await previousTransport?.close()
        await previousTransport?.waitForExit()
        let box = IDEAgentHostBox(host)
        let writeFlag = self.writeFlag
        let workspace = IDEAgentWorkspace(root: root, box: box, isolated: rootOverride != nil) { [weak self] path, before, after in
            let isRevert = writeFlag.isReverting
            Task { @MainActor in self?.noteAgentWrite(path: path, before: before, after: after, isRevert: isRevert) }
        }
        agentWorkspace = workspace
        var environment = await host.agentCommandEnvironment()
        for (key, value) in definition.env { environment[key] = value }
        for (key, value) in settings.acpKeychainEnv(for: definition.id) { environment[key] = value }
        // The launch is decided here, at the moment a process starts, from what is installed now:
        // a custom command, the active managed adapter, a verified system adapter, or the CLI's
        // own ACP mode. Nothing is downloaded, and `npx` is never used.
        let launch: IDEACPResolvedLaunch
        switch IDEACPAdapterManager.shared.resolutionForLaunch(for: definition, pathValue: environment["PATH"] ?? "") {
        case .launch(let resolved):
            launch = resolved
        case .unavailable(let reason):
            acpLiveState = .failed(reason.message)
            throw ACPError.agentError(JSONRPCError(code: -32_000, message: reason.message))
        }
        acpLiveState = .connecting
        // The process holds a lease on its adapter version for as long as it runs, in the same
        // registry the store consults before it removes or replaces anything.
        let transport = IDEACPTransport(
            definition: definition, launch: launch, workingDirectory: root, environment: environment,
            leases: IDEACPAdapterManager.shared.store.leases)
        var services = IDEACPHostServices.make(workspace: workspace, root: root, environment: environment, jobs: jobs)
        services.askText = { [weak self] prompt in await self?.askElicitation(prompt) }
        let provider = acpProviderEntry
        // `UMBRA_ACP_RECORD_DIR` records this process's traffic for replay tests (`IDEACPRecorder`).
        let recorder = IDEACPRecorder.make(agent: definition.displayName, version: launch.version)
        let created = ACPClientSession(
            transport: recorder?.wrap(transport) ?? transport,
            hostServices: services,
            cwd: root.path,
            mode: mode,
            rules: currentRules(root: root),
            requestTimeout: acpRequestTimeout,
            permissionTimeout: acpPermissionTimeout,
            checkpoints: await ensureCheckpointLog(),
            authenticationPolicy: provider?.authenticationPolicy ?? .automatic,
            extensions: (provider?.extensions ?? []).map { $0.make() },
            supportsSubagents: true,
            preferredProtocolVersion: definition.useACPv2 ? 2 : acpProtocolVersion)
        // What the previous process was doing is over.
        settleExternalSubagents()
        acpTransport = transport
        acpSession = created
        acpFingerprint = fingerprint
        // Asked for before any session exists, so no child report is missed.
        let childEvents = await created.childEvents()
        acpChildTask = Task { [weak self] in
            for await event in childEvents {
                guard let self, self.acpSession === created else {
                    return
                }
                self.handle(event)
            }
        }
        do {
            showStartupStep(.starting(definition.displayName))
            let response = try await created.connect()
            let earlier = acpHasEarlierTranscript
            let savedID = lastACPSessionID
            var notice: String?
            let plan = IDEACPSessionResume.plan(
                savedSessionID: savedID,
                agentSupportsLoad: response.agentCapabilities.loadSession,
                agentSupportsResume: response.agentCapabilities.supportsResume,
                hasEarlierTranscript: earlier)
            // A new session that will be handed earlier messages, or a restored one that was, can read the rest.
            let servesArchive: Bool = switch plan {
            case .load, .resume:
                !conversationArchive.isEmpty
            case .create:
                earlier || !carriedTurns.isEmpty
            }
            await serveConversationArchive(to: created, if: servesArchive)
            switch plan {
            case .load(let id), .resume(let id):
                do {
                    showStartupStep(.loadingSession(definition.displayName))
                    if case .resume = plan {
                        _ = try await created.resumeSession(id: id)
                    } else {
                        _ = try await created.loadSession(id: id)
                    }
                    // The agent still has the conversation itself.
                    acpOwesHandoff = false
                    if earlier, acpExplainedSessionID != id {
                        acpExplainedSessionID = id
                        notice = IDEACPSessionResume.restoredNotice
                    }
                } catch {
                    // Authentication stays on this agent. A stale id is not reused.
                    if IDEACPAuth.isAuthenticationFailure(error) { throw error }
                    lastACPSessionID = nil
                    // The new session will be handed the transcript, so it gets the server whatever the load had.
                    await serveConversationArchive(to: created, if: earlier || !carriedTurns.isEmpty)
                    showStartupStep(.creatingSession(definition.displayName))
                    _ = try await created.newSession()
                    acpOwesHandoff = earlier
                    notice = IDEACPSessionResume.staleNotice
                }
            case .create(let createdNotice):
                showStartupStep(.creatingSession(definition.displayName))
                _ = try await created.newSession()
                acpOwesHandoff = earlier
                if let createdNotice, !acpExplainedFreshSession {
                    acpExplainedFreshSession = true
                    notice = createdNotice
                }
            }
            // An agent that runs tools itself (Muse) gets Umbra's permission mode as its own approval mode.
            await applyAgentMode(for: mode, session: created)
            await applyChosenSettings(to: created)
            showStartupStep(.ready)
            lastACPSessionID = IDEACPSessionResume.normalizedSessionID(await created.sessionId)
            acpLaunchFingerprint = fingerprint
            acpAgentName = definition.displayName
            acpLiveState = .connected
            // Options can change outside a run (Kiro sends its effort levels after `session/new`, and new ones
            // with each model), so the header follows `config_option_update` instead of waiting for a turn.
            await created.observeConfigOptions { [weak self] _ in
                Task { @MainActor in self?.refreshACPHeaderState() }
            }
            refreshACPHeaderState()
            if let notice { appendNotice(notice) }
            if definition.useACPv2, !acpExplainedProtocolVersion {
                acpExplainedProtocolVersion = true
                appendNotice(created.negotiatedProtocolVersion == 2
                    ? IDEACPV2Notes.negotiated(agent: definition.displayName)
                    : IDEACPV2Notes.fellBack(agent: definition.displayName))
            }
            // A newer adapter version is used by new processes only; a running chat is never moved.
            // Say so when this chat's agent starts again on a different version.
            if let version = launch.version {
                if let earlier = acpLaunchedVersion, earlier != version {
                    appendNotice("\(definition.displayName) adapter is now \(version). This chat used \(earlier) before.")
                }
                acpLaunchedVersion = version
            }
            return created
        } catch {
            let failed = acpSession
            let failedTransport = acpTransport
            let methods = await failed?.initializeResponse?.authMethods ?? []
            let method = methods.first?.name ?? "sign in"
            acpSession = nil
            acpTransport = nil
            acpFingerprint = nil
            invalidateACPHeader()
            // Close here, before the error is shown, so a rejected handshake does not leave
            // the agent process running. `close` sends the signal and returns. The transport
            // is closed too: a failed initialize drops the session's connection first.
            await failed?.close()
            await failedTransport?.close()
            await failedTransport?.waitForExit()
            // Only an agent that never signs in on its own is judged by the code alone: the Claude Code
            // and Codex adapters also answer -32000 for a missing CLI, which is not a sign-in.
            let userInitiated = provider?.authenticationPolicy == .userInitiated
            if IDEACPAuth.isAuthenticationFailure(error)
                || (userInitiated && IDEACPAuth.isAuthenticationRequired(error, agentAdvertisedMethods: !methods.isEmpty)) {
                acpLiveState = .authenticationRequired(method)
                if provider?.authenticationPolicy == .userInitiated {
                    let agentMessage = (error as? ACPError).flatMap { if case .agentError(let rpc) = $0 { rpc.message } else { nil } } ?? ""
                    throw ACPError.agentError(JSONRPCError(
                        code: -32_000,
                        message: IDEACPAuth.signInMessage(
                            agent: definition.displayName, agentMessage: agentMessage, loginCommand: provider?.loginCommand)))
                }
                throw ACPError.agentError(JSONRPCError(
                    code: -32_000,
                    message: "\(definition.displayName) needs authentication (\(method))."))
            }
            let message = Self.acpDiagnostic(
                IDEACPSecretScrubber.scrub(error.localizedDescription), stderr: failedTransport?.recentStderr ?? "")
            acpLiveState = .failed(message)
            throw ACPError.agentError(JSONRPCError(code: -32_000, message: message))
        }
    }

    /// Binds this chat to an agent without copying another chat's transcript.
    func bindProvider(_ binding: IDEACPBinding) {
        let previous = resolvedACPAgentID
        acpPin = binding
        if var choice = modelChoice {
            choice.acpAgentID = binding.agentID
            modelChoice = choice
        }
        if binding.agentID != previous {
            lastACPSessionID = nil
            acpLaunchFingerprint = nil
        }
        guard isEmpty, !isRunning else {
            return
        }
        releaseACPProcess()
    }

    /// The prompt for an external agent: the message, after the earlier conversation when this session is new
    /// and the agent never saw it. `entryID` is the message's own row; only what comes before it is handed off.
    private func acpPrompt(_ message: String, before entryID: UUID?) -> [ACPContentBlock] {
        guard acpOwesHandoff || !carriedTurns.isEmpty else {
            return [.text(message)]
        }
        acpOwesHandoff = false
        let turns = entryID == nil ? carriedTurns + IDEACPHandoff.turns(from: entries) : pendingHandoffTurns(before: entryID)
        // What `read_conversation` reads: the turns of this handoff, by its numbers. Written before the prompt goes.
        var served = false
        if acpServesArchive {
            conversationArchive = ConversationHandoff.readable(turns)
            served = IDEACPConversationServer.write(conversationArchive, to: conversationArchiveURL)
        }
        guard let handoff = takeHandoff(
            before: entryID, contextWindow: nil, requestBytes: message.utf8.count,
            turns: turns, retrievalTool: served ? ReadConversationTool.name : nil)
        else { return [.text(message)] }
        return [.text(handoff), .text(message)]
    }

    private var conversationArchiveURL: URL {
        IDEACPConversationServer.archiveURL(
            store: store, projectRoot: host?.agentProjectRoot?.path, conversationID: conversationID)
    }

    /// Lists the `read_conversation` server for the session about to be made, when `condition` holds and the
    /// helper is there; writes the saved archive first, so a restored session reads what it was handed.
    private func serveConversationArchive(to session: ACPClientSession, if condition: Bool) async {
        guard condition, let helper = IDEACPConversationServer.locateHelper() else {
            acpServesArchive = false
            await session.setMCPServers([])
            return
        }
        let url = conversationArchiveURL
        guard IDEACPConversationServer.write(conversationArchive, to: url) else {
            acpServesArchive = false
            await session.setMCPServers([])
            return
        }
        acpServesArchive = true
        await session.setMCPServers([IDEACPConversationServer.entry(helper: helper, archive: url)])
    }

    /// The handoff block for a backend that has not seen this chat's earlier messages: the carried chat's,
    /// then this transcript's before `entryID`. Says so when some were left out. Clears `carriedTurns`.
    private func takeHandoff(
        before entryID: UUID?, contextWindow: Int?, requestBytes: Int,
        turns given: [HandoffTurn]? = nil, retrievalTool: String? = nil
    ) -> String? {
        let turns = given ?? pendingHandoffTurns(before: entryID)
        carriedTurns = []
        guard let handoff = ConversationHandoff.make(
            turns: turns, contextWindow: contextWindow, requestBytes: requestBytes, retrievalTool: retrievalTool)
        else { return nil }
        if let notice = IDEACPHandoff.partialNotice(handoff) { appendNotice(notice) }
        return handoff.text
    }

    /// For Umbra Native: a session whose history holds no message yet, in a chat that already has some
    /// (it ran on an external agent before, or continues another chat), gets them with this message.
    private func nativeHandoff(before entryID: UUID, session: AgentSession, requestBytes: Int) async -> String? {
        let sawConversation = Self.holdsConversation(await session.items)
        guard !sawConversation else {
            carriedTurns = []
            return nil
        }
        // The session was made with `read_conversation` over the archive when one was fixed for it.
        let archive = conversationArchive
        return takeHandoff(
            before: entryID, contextWindow: await session.contextWindow, requestBytes: requestBytes,
            turns: archive.isEmpty ? nil : archive,
            retrievalTool: archive.isEmpty ? nil : ReadConversationTool.name)
    }

    static func holdsConversation(_ items: [ConversationItem]) -> Bool {
        items.contains { item in
            switch item {
            case .user, .userParts, .assistant:
                true
            default:
                false
            }
        }
    }

    /// The carried chat's turns, then this transcript's before `entryID` (before the newest user message when nil).
    private func pendingHandoffTurns(before entryID: UUID?) -> [HandoffTurn] {
        let end = entryID.flatMap { id in entries.firstIndex { $0.id == id } }
            ?? entries.lastIndex { $0.kind == .user } ?? entries.endIndex
        return carriedTurns + IDEACPHandoff.turns(from: entries[..<end])
    }

    /// Messages already in the transcript, not counting the one being sent now.
    private var acpHasEarlierTranscript: Bool {
        entries.contains { $0.kind == .assistant } || entries.filter { $0.kind == .user }.count > 1
    }

    /// Remembers the agent this transcript started with. A chat that already chose a model
    /// keeps that choice; an unpinned docked chat takes the default it is about to use.
    private func pinProviderIfNeeded(root: URL) {
        guard acpPin == nil, modelChoice == nil else {
            return
        }
        acpPin = IDEACPBinding(agentID: settings.agentIDForNewChats(in: host?.agentProjectRoot ?? root))
    }

    private func releaseACPProcess() {
        settleExternalSubagents()
        let transport = acpTransport
        let session = acpSession
        acpSession = nil
        acpTransport = nil
        acpFingerprint = nil
        acpLiveState = .idle
        acpAvailableModes = []
        acpCurrentModeID = nil
        acpConfigOptions = []
        acpAvailableModels = []
        acpCurrentModelID = nil
        invalidateACPHeader()
        retireACPProcess(session: session, transport: transport)
    }

    /// Closes the agent and waits until that process has been reaped. The next launch awaits this.
    private func retireACPProcess(session: ACPClientSession?, transport: IDEACPTransport?) {
        let previous = acpShutdown
        acpShutdown = Task.detached {
            await previous?.value
            await session?.close()
            await transport?.close()
            await transport?.waitForExit()
        }
    }

    /// Appends a scrubbed, short stderr tail when the agent wrote one.
    private static func acpDiagnostic(_ message: String, stderr: String) -> String {
        let scrubbed = IDEACPSecretScrubber.scrub(message)
        guard let detail = IDEACPDiagnostics.detail(stderr) else {
            return scrubbed
        }
        if scrubbed.contains(detail) {
            return scrubbed
        }
        return scrubbed + "\n" + detail
    }

    /// Drops header updates that already started. The session they read may close underneath them.
    private func invalidateACPHeader() {
        acpHeaderEpoch += 1
        acpHeaderTask = nil
    }

    /// Runs header work after anything already queued. `epoch` is captured when the work is queued;
    /// the work discards its result when `invalidateACPHeader` has run since then.
    private func enqueueACPHeader(_ work: @escaping @MainActor (Int) async -> Void) {
        let epoch = acpHeaderEpoch
        let previous = acpHeaderTask
        acpHeaderTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, epoch == self.acpHeaderEpoch else {
                return
            }
            await work(epoch)
        }
    }

    /// Sets one option the agent advertised. Values come from that option, not from a built-in list.
    func setACPConfig(id: String, value: String) {
        guard let acpSession else {
            return
        }
        let session = acpSession
        let option = acpConfigOptions.first { $0.id == id }
        let agentID = resolvedACPAgentID
        enqueueACPHeader { [weak self] epoch in
            guard let self else {
                return
            }
            do {
                guard let sessionID = await session.sessionId else {
                    return
                }
                let options = try await session.setConfigOption(
                    sessionId: sessionID, configId: id, value: value)
                // Chosen even when the chat was emptied meanwhile: the next session starts with it.
                if let option { self.acpChosen.chooseOption(option, value: value, agentID: agentID) }
                guard epoch == self.acpHeaderEpoch else {
                    return
                }
                self.acpConfigOptions = options
            } catch {
                guard epoch == self.acpHeaderEpoch else {
                    return
                }
                self.appendError(IDEACPSecretScrubber.scrub(error.localizedDescription))
            }
        }
    }

    private func refreshACPHeaderState() {
        guard let acpSession else {
            return
        }
        let session = acpSession
        enqueueACPHeader { [weak self] epoch in
            guard let self else {
                return
            }
            let modes = await session.modeState?.availableModes ?? []
            let modeID = await session.currentModeId
            let options = await session.configOptions
            let models = await session.modelState
            guard epoch == self.acpHeaderEpoch else {
                return
            }
            self.acpAvailableModes = modes
            self.acpCurrentModeID = modeID
            self.acpConfigOptions = options
            let modelIsAnOption = options.contains { $0.category == "model" }
            self.acpAvailableModels = modelIsAnOption ? [] : models?.availableModels ?? []
            self.acpCurrentModelID = modelIsAnOption ? nil : models?.currentModelId
        }
    }

    /// Switches the agent's model (`session/set_model`), only among the models it advertised.
    func setACPModel(_ modelID: String) {
        guard let acpSession, acpAvailableModels.contains(where: { $0.modelId == modelID }) else {
            return
        }
        let session = acpSession
        let agentID = resolvedACPAgentID
        enqueueACPHeader { [weak self] epoch in
            guard let self else {
                return
            }
            do {
                try await session.setModel(modelID)
                self.acpChosen.chooseModel(modelID, agentID: agentID)
                guard epoch == self.acpHeaderEpoch else {
                    return
                }
                self.acpCurrentModelID = modelID
            } catch {
                guard epoch == self.acpHeaderEpoch else {
                    return
                }
                self.appendError(IDEACPSecretScrubber.scrub(error.localizedDescription))
            }
        }
    }

    /// Puts what the user picked in the model picker (model, effort, speed, other options) onto a session that
    /// just started, so `/clear` and a restarted agent keep it. Each request can change what the agent
    /// advertises, so it asks again after every one; a value the agent no longer offers is skipped, and a
    /// request that fails is said once and not tried again.
    private func applyChosenSettings(to session: ACPClientSession) async {
        acpChosen.dropUnless(agentID: resolvedACPAgentID)
        guard !acpChosen.isEmpty else {
            return
        }
        var tried: Set<String> = []
        while let step = acpChosen.nextStep(
            models: await session.modelState, options: await session.configOptions, excluding: tried) {
            tried.insert(step.key)
            do {
                switch step {
                case .setModel(let modelID):
                    try await session.setModel(modelID)
                case let .setOption(id, value):
                    guard let sessionID = await session.sessionId else {
                        return
                    }
                    try await session.setConfigOption(sessionId: sessionID, configId: id, value: value)
                }
            } catch {
                appendNotice("Could not set your earlier model choice again: \(IDEACPSecretScrubber.scrub(error.localizedDescription))")
                return
            }
        }
    }

    /// Sets the agent's own mode to match Umbra's permission mode when its catalog entry maps one
    /// (Muse's approval modes, Cursor's plan mode) and the agent advertised that mode.
    private func applyAgentMode(for mode: PermissionMode, session: ACPClientSession) async {
        guard let entry = acpProviderEntry, !entry.permissionModeMap.isEmpty else {
            return
        }
        let advertised = await session.modeState?.availableModes.map(\.id) ?? []
        let current = await session.currentModeId
        guard let target = entry.agentModeID(for: mode, current: current, advertised: advertised) else {
            return
        }
        do {
            try await session.setAgentMode(target)
            acpCurrentModeID = target
        } catch {
            appendNotice(
                "Could not switch \(acpAgentName ?? entry.name) to its “\(target)” mode: " +
                "\(IDEACPSecretScrubber.scrub(error.localizedDescription))")
        }
    }

    /// Switches the external agent's own mode (`session/set_mode`). Umbra's `PermissionMode`
    /// continues to gate local fs/terminal effects independently (plan step 6).
    func setACPMode(_ modeID: String) {
        guard let acpSession else {
            return
        }
        Task {
            do {
                try await acpSession.setAgentMode(modeID)
                acpCurrentModeID = modeID
            } catch {
                appendError(error.localizedDescription)
            }
        }
    }

    private func consumeACP(
        _ stream: AsyncStream<AgentEvent>, session: ACPClientSession,
        snapshot: IDEACPWorkspaceSnapshot, root: URL
    ) async {
        persist(items: Self.acpItems(entries), checkpoints: await session.checkpoints?.snapshot() ?? [], interrupted: true)
        let updates = Task { [weak self] in
            var lastSaved: [IDEAgentFileChange] = []
            while !Task.isCancelled {
                guard let self, self.isRunning else {
                    return
                }
                let run = self.currentRun
                let checkpointed = await Self.completedChanges(session.checkpoints, run: run)
                let terminals = await session.stoppableTerminalCalls
                self.jobs.link(await session.terminalCallIDs)
                let reported = Self.relativeEdits(await session.reportedFileEdits, root: root)
                // Compared off the main actor too: that reads every text of the project twice.
                let scan = Task.detached(priority: .utility) {
                    let current = IDEACPWorkspaceSnapshot.capture(root: root)
                    return (isLimited: current.isLimited, changes: current.changes(since: snapshot, reported: reported))
                }
                let (isLimited, observed) = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
                guard !Task.isCancelled, self.currentRun == run, self.isRunning else {
                    if Task.isCancelled || !self.isRunning {
                        return
                    }
                    continue
                }
                let known = Set(checkpointed.map(\.path))
                if self.stoppableTerminalCalls != terminals { self.stoppableTerminalCalls = terminals }
                self.changeScanLimited = isLimited || snapshot.isLimited
                self.publishLiveChanges(checkpointed + observed.filter { !known.contains($0.path) })
                if lastSaved != checkpointed {
                    lastSaved = checkpointed
                    let saved = await session.checkpoints?.snapshot() ?? []
                    guard !Task.isCancelled, self.isRunning else {
                        return
                    }
                    self.persist(items: Self.acpItems(self.entries), checkpoints: saved, interrupted: true)
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        defer { updates.cancel() }
        for await event in stream {
            handle(event)
            if case .runStarted = event { refreshACPHeaderState() }
        }
        updates.cancel()
        guard !Task.isCancelled else {
            return
        }
        flush()
        if let currentRun, let checkpoints = session.checkpoints {
            let after = await Task.detached { IDEACPWorkspaceSnapshot.capture(root: root) }.value
            guard !Task.isCancelled else {
                return
            }
            let reported = Self.relativeEdits(await session.reportedFileEdits, root: root)
            changeScanLimited = after.isLimited || snapshot.isLimited
            let excludeUnconfirmed = sharedCheckoutDuringRun
            let observed = await IDEACPWorkspaceSnapshot.record(
                before: snapshot, after: after, run: currentRun, checkpoints: checkpoints,
                reported: reported, excludeUnconfirmed: excludeUnconfirmed)
            let byPath = Dictionary(uniqueKeysWithValues: observed.map { ($0.path, $0) })
            let changes = await Self.completedChanges(checkpoints, run: currentRun)
            if !changes.isEmpty {
                var entry = IDEAgentEntry(kind: .changes, text: "")
                entry.run = currentRun
                entry.fileChanges = changes.map { byPath[$0.path] ?? $0 }
                entry.changeScanLimited = changeScanLimited
                append(entry)
            }
            if excludeUnconfirmed {
                appendReviewOnlyChanges(observed.filter(\.inferredFromDisk))
            }
            if changeScanLimited && changes.isEmpty && !(excludeUnconfirmed && observed.contains(where: \.inferredFromDisk)) {
                appendNotice("The file scan could not cover every workspace file.")
            }
        }
        currentRun = nil
        jobs.link(await session.terminalCallIDs)
        isRunning = false
        // A child can still be asking after the turn that started it has ended.
        isAwaitingUser = subagents.hasWaiting
        status = nil
        runRules = PermissionRules()
        fileClaims?.release(tab: id)
        // Transcript persistence via the host blob; items are synthesized from the transcript.
        persist(items: Self.acpItems(entries), checkpoints: await session.checkpoints?.snapshot() ?? [])
        onRunFinished?()
        if let ending = lastEnding {
            let lastAnswer = entries.last { $0.kind == .assistant }?.text ?? ""
            onAttention?(.finished(ending, summary: Self.firstLine(of: lastAnswer, limit: 140)))
        }
        if case .failed(let message) = lastEnding {
            acpLiveState = .failed(IDEACPSecretScrubber.scrub(message))
            if let index = entries.lastIndex(where: { $0.kind == .error }) {
                entries[index].text = Self.acpDiagnostic(entries[index].text, stderr: acpTransport?.recentStderr ?? "")
            }
        }
        refreshACPHeaderState()
        drainQueue()
    }

    private static func relativeEdits(_ edits: [String: ACPClientSession.ReportedFileEdit], root: URL)
        -> [String: ACPClientSession.ReportedFileEdit] {
        let jail = PathJail(root: root)
        return edits.values.reduce(into: [:]) { paths, edit in
            guard let url = try? jail.resolve(edit.path) else {
                return
            }
            paths[jail.relativePath(of: url)] = edit
        }
    }

    func markSharedCheckout() { sharedCheckoutDuringRun = true }

    private func appendReviewOnlyChanges(_ changes: [IDEAgentFileChange]) {
        guard !changes.isEmpty else {
            return
        }
        let id = UUID()
        let blobs = checkpointBlobs()
        for change in changes {
            if let original = change.original { blobs?.put(original, run: id, path: change.path) }
        }
        var entry = IDEAgentEntry(kind: .changes, text: "")
        entry.run = id
        entry.fileChanges = changes
        entry.isReviewOnly = true
        entry.changeScanLimited = changeScanLimited
        append(entry)
    }

    /// Restarts a crashed ACP agent process; the next send respawns it.
    func restartACP() {
        settleExternalSubagents()
        let transport = acpTransport
        let session = acpSession
        acpSession = nil
        acpTransport = nil
        acpFingerprint = nil
        acpLiveState = .idle
        invalidateACPHeader()
        retireACPProcess(session: session, transport: transport)
        appendNotice("The ACP agent will restart on the next message.")
    }

    /// The run never started. A Retry that was waiting stays, so the button is still there.
    private func abandonRun(error: String) {
        dismissRetryError = false
        append(.init(kind: .error, text: error))
        activityOutcome = "Failed to start"
        isRunning = false
        saveHostActivity()
        status = nil
    }

    /// Stop was pressed before the run began: say so and put anything queued back in the field.
    private func endBeforeStarting() {
        dismissRetryError = false
        append(.init(kind: .notice, text: "Stopped."))
        activityOutcome = "Stopped"
        isRunning = false
        saveHostActivity()
        status = nil
        lastEnding = .stopped
        drainQueue()
    }

    /// The message `submit` hands to a backend: transcript text, model text, and where mentions resolve.
    private struct OutgoingMessage {
        var context: String
        var body: String
        var mentionText: String
        var typed: String
        var entryID: UUID
        var root: URL
    }

    /// Resolves `@` mentions and sends the prompt to the external agent.
    private func sendACP(_ message: OutgoingMessage, to acp: ACPClientSession) async -> AsyncStream<AgentEvent>? {
        let resolution = await IDEAgentMentionResolver.resolve(
            message.mentionText, sources: mentionSources(root: message.root, typed: message.typed))
        noteBrowserNotesSent(resolution)
        if let index = entries.firstIndex(where: { $0.id == message.entryID }) {
            entries[index].attachments = resolution.attachments.map(\.summary)
        }
        if stopRequested {
            return nil
        }
        if let index = entries.lastIndex(where: \.canRetry) { entries[index].canRetry = false }
        let text = message.context + "\n\n" + message.body + resolution.modelBlock
        return await acp.send(prompt: acpPrompt(text, before: message.entryID))
    }

    /// Frames the message, including mentions, a native handoff and any images, and sends it.
    private func sendLocal(
        _ message: OutgoingMessage, images: [IDEAttachedImage], session: AgentSession
    ) async -> AsyncStream<AgentEvent>? {
        var framed = await frame(message, session: session)
        if let handoff = await nativeHandoff(before: message.entryID, session: session, requestBytes: framed.utf8.count) {
            framed = handoff + "\n\n" + framed
        }
        if stopRequested {
            return nil
        }
        // The new message is on its way, so the previous failure's Retry no longer applies, nor Resume.
        if let index = entries.lastIndex(where: \.canRetry) { entries[index].canRetry = false }
        clearResume()
        guard !images.isEmpty else {
            return await session.send(framed)
        }
        // Image bytes live beside the session, referenced by id; never inline in the history.
        var parts: [UserPart] = [.text(framed)]
        if let store = self.store {
            for image in images {
                guard let id = try? store.saveImage(
                    image.data, mediaType: image.mediaType,
                    sessionID: self.conversationID, projectRoot: message.root.path)
                else { continue }
                parts.append(.image(id: id, mediaType: image.mediaType))
            }
        }
        return await session.send(parts: parts)
    }

    /// What the model is sent: the editor's state, the message, and what its `@` mentions attach. Files
    /// attached whole are recorded as read, so an edit to one needs no `read_file` first.
    private func frame(_ message: OutgoingMessage, session: AgentSession) async -> String {
        if repositoryScope != nil {
            if let index = entries.firstIndex(where: { $0.id == message.entryID }) {
                entries[index].itemIndex = await session.items.count
            }
            return message.body
        }
        if delegation != nil {
            return message.body
        }
        let resolution = await IDEAgentMentionResolver.resolve(
            message.mentionText, sources: mentionSources(root: message.root, typed: message.typed))
        noteBrowserNotesSent(resolution)
        if let index = entries.firstIndex(where: { $0.id == message.entryID }) {
            entries[index].attachments = resolution.attachments.map(\.summary)
            // Where this message will sit in the history: what rewinding cuts before.
            entries[index].itemIndex = await session.items.count
        }
        for (mention, reason) in resolution.unresolved {
            // A bare word with no slash or dot is probably a name (@alex), not a path that failed.
            if reason == "no such file", !mention.contains("/"), !mention.contains(".") { continue }
            appendNotice("Could not attach \(mention): \(reason.trimmingCharacters(in: CharacterSet(charactersIn: "."))).")
        }
        for attachment in resolution.attachments {
            if let read = attachment.readFile { await session.recordRead(path: read.path, text: read.text) }
        }
        return message.context + "\n\n" + message.body + resolution.modelBlock
    }

    /// A file was written by this chat's run: tell Local History which chat and message did it.
    private func noteAgentWrite(path: String, before: String?, after: String?, isRevert: Bool) {
        guard rootOverride == nil else {
            return
        }
        if isRevert {
            host?.agentRecordWrite(path: path, before: before, after: after, source: .revert, group: nil)
        } else {
            let prompt = entries.last { $0.kind == .user }?.text ?? ""
            host?.agentRecordWrite(
                path: path, before: before, after: after, source: .agent(tab: title, prompt: String(prompt.prefix(200))), group: currentRun)
        }
    }

    /// The notes this message carried are marked sent, and the next message attaches open notes again.
    private func noteBrowserNotesSent(_ resolution: IDEAgentMentionResolution) {
        guard !resolution.sentNoteIDs.isEmpty else {
            return
        }
        host?.agentBrowserTab?.markBrowserNotesSent(resolution.sentNoteIDs)
        attachesBrowserNotes = true
    }

    private func mentionSources(root: URL, typed: String) -> IDEAgentMentionSources {
        var sources = IDEAgentMentionSources(projectRoot: root)
        if delegation == nil, !isACPConversation, let mcp {
            // Naming a resource is the consent to read it, so a command file cannot name one for you.
            let named = Set(IDEAgentMentionToken.scan(typed).map(\.text))
            sources.readMCPResource = { [weak mcp] server, uri in
                guard named.contains("mcp:\(server):\(uri)"), let mcp else {
                    throw MCPError.server(code: -32_000, message: "an MCP resource is attached only when you name it in your message")
                }
                return try await mcp.readResource(server: server, uri: uri)
            }
        }
        let secrets = SecretFilePolicy.patterns(from: settings.secretFilePatterns)
        sources.secretPatterns = secrets
        if let workspace = agentWorkspace {
            sources.readText = { try await workspace.readText(path: $0) }
            sources.listDirectory = { path in
                let folder = path.hasSuffix("/") ? String(path.dropLast()) : path
                return (try? await workspace.listDirectory(path: folder))?.map { $0.isDirectory ? $0.name + "/" : $0.name }
            }
        }
        sources.selection = { [weak host] in host?.agentSelection() }
        sources.problems = { [weak host] in host?.agentProblems() ?? [] }
        sources.openFiles = { [weak host] in host?.agentOpenFilePaths() ?? [] }
        sources.terminalTail = { [weak host] in host?.agentTerminalTail(lines: $0) }
        sources.browserNotes = { [weak host] in host?.agentBrowserTab?.browserNotes() ?? [] }
        sources.pendingBrowserNotes = { [weak self, weak host] in
            guard let self, self.attachesBrowserNotes else {
                return []
            }
            return (host?.agentBrowserTab?.browserNotes() ?? []).filter { $0.status == .open }
        }
        sources.skill = { [weak self] name in self?.commandCatalog?.skillCatalog.skill(named: name) }
        if let workspace = agentWorkspace, let host {
            let box = IDEAgentHostBox(host)
            var git = IDEAgentGitSource(
                projectRoot: root, secretPatterns: secrets) { await box.read(default: [:]) { $0.agentUnsavedBuffers() } }
            git.runner = host.agentGitRunner()
            git.confirmTrust = { await box.confirmGitTrust($0) }
            sources.gitDiff = {
                guard await GitRepository.discover(from: root, runner: git.runner) != nil else {
                    return nil
                }
                let context = ToolContext(workspace: workspace, ledger: ReadLedger(), callID: "mention")
                let output = await IDEGitDiffTool(source: git).execute(argumentsJSON: "{}", context: context)
                return output.isError ? nil : output.text
            }
        }
        return sources
    }

    // MARK: - Commands you run yourself

    /// `!command` in the message field: runs it in the project like a terminal would, without asking (you
    /// wrote it), shows the output as a command card, and gives the agent the output with your next message.
    /// Not while a run is going. `!command &` instead leaves it running as a job: no time limit, the chat
    /// stays free, and nothing is sent to the agent. Returns whether it did that.
    @discardableResult
    func runShell(_ command: String) -> Bool {
        guard repositoryScope == nil else { appendNotice("Commands are disabled for linked folders."); return false }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !isCompacting, !trimmed.isEmpty, let host, let root = effectiveRoot else {
            return false
        }
        draft = ""
        promptRecall.reset()
        if let background = Self.backgroundCommand(trimmed) {
            appendNotice("Running in the background with no time limit: \(background). Its output and Stop are under Commands.")
            startBackgroundJob(background, directory: root.path, prompt: "!" + trimmed)
            return true
        }
        append(IDEAgentEntry(kind: .user, text: "!" + trimmed))
        let callID = "shell-" + UUID().uuidString
        let arguments = (try? JSONValue.object(["command": .string(trimmed)]).serialized()) ?? "{}"
        var entry = IDEAgentEntry(kind: .toolCall(name: "run_command"), text: arguments, callID: callID)
        entry.toolStartedAt = Date()
        entry.workingDirectory = root.path
        append(entry)
        isRunning = true
        status = "Running…"
        let jobs = self.jobs
        var job = IDEAgentJob(origin: .you, command: trimmed, directory: root.path)
        job.callID = callID
        let started = job
        shellTask = Task { [weak self] in
            let timeout = IDEAgentShellContext.timeout
            var output: ToolOutput
            var formatted: String
            do {
                let environment = await host.agentCommandEnvironment()
                let result = try await jobs.run(
                    AgentCommandSpec(command: trimmed, workingDirectory: root, environment: environment, timeout: timeout),
                    as: started) { chunk in Task { @MainActor in self?.handle(.toolCallOutput(id: callID, chunk: chunk)) } }
                formatted = IDERunCommandTool.format(command: trimmed, result: result, timeout: timeout)
                output = ToolOutput(formatted, isError: result.exitCode != 0)
                if result.timedOut { self?.appendNotice("To leave a command running, end it with &: !\(trimmed) &") }
            } catch {
                formatted = "$ \(trimmed)\n\(error.localizedDescription)"
                output = .error(error.localizedDescription)
            }
            guard let self else {
                return
            }
            self.finishUserShell(callID: callID, output: output, formatted: formatted)
        }
        return false
    }

    /// Puts the user-run command's output on the transcript and ends that run.
    private func finishUserShell(callID: String, output: ToolOutput, formatted: String) {
        handle(.toolCallFinished(id: callID, name: "run_command", output: output))
        shellContext.append(formatted)
        shellContext = IDEAgentShellContext.bounded(shellContext)
        activityOutcome = Task.isCancelled ? "Stopped" : output.isError ? "Failed" : "Completed"
        isRunning = false
        status = nil
        shellTask = nil
        saveHostActivity()
    }

    /// The command of a `!command &` line: one trailing `&`, not `&&`, `|&` or an escaped one.
    static func backgroundCommand(_ command: String) -> String? {
        guard command.hasSuffix("&"), let before = command.dropLast().last, !"&|\\>".contains(before) else {
            return nil
        }
        let rest = command.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    /// Runs one prompt on the helper model in a read-only child and pastes its report into the
    /// chat (`/local`). Read-only like `explore`: the helper never changes files. Needs a helper
    /// model that passes the gate; a different on-device model than the chat's own is refused,
    /// since only one MLX model stays resident.
    func runLocal(prompt: String) {
        guard repositoryScope == nil else { appendNotice("Local helpers are disabled for linked folders."); return }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            appendNotice("Give the helper something to do: /local <prompt>.")
            return
        }
        guard let host, let root = effectiveRoot else {
            append(.init(kind: .error, text: "Open a project folder first; the agent works inside one."))
            return
        }
        guard !isRunning, !isCompacting else {
            appendNotice("Wait for the current run to finish before asking the helper model.")
            return
        }
        guard let helper = settings.helperChoice else {
            appendNotice("No helper model is set. Choose one in the agent settings first.")
            return
        }
        if let issue = settings.clientFactory().helperIssue() {
            appendNotice(issue)
            return
        }
        if helper.provider == .mlx, effectiveChoice.provider == .mlx, helper.model != effectiveChoice.model {
            appendNotice(
                "The helper model is a different on-device model than this chat's; only one stays loaded. " +
                "Switch the chat or the helper to the same model first.")
            return
        }
        let child: ChildClient
        do {
            child = try helperClientFactory(settings)
        } catch {
            append(.init(kind: .error, text: error.localizedDescription))
            return
        }
        commandCatalog?.invalidate()
        promptRecall.reset()
        draft = ""
        append(IDEAgentEntry(kind: .user, text: "/local " + trimmed))
        turnStart = entries.count
        stopRequested = false
        isRunning = true
        status = "Asking the helper model…"
        runTask = Task { [weak self] in
            guard let self else {
                return
            }
            let box = IDEAgentHostBox(host)
            let workspace = self.agentWorkspace ?? IDEAgentWorkspace(root: root, box: box, isolated: self.rootOverride != nil)
            self.agentWorkspace = workspace
            let configuration = AgentConfiguration(
                model: child.model,
                systemPrompt: SystemPrompt.make(projectRoot: workspace.rootPath, mode: .plan, variant: .local),
                maxIterations: 15,
                contextWindow: child.contextWindow,
                mode: .plan,
                permissions: self.currentRules(root: root),
                secretPatterns: SecretFilePolicy.patterns(from: settings.secretFilePatterns),
                shapeToolOutput: { IDEAgentOutputScrubber.shape($0) })
            let helperSession = AgentSession(
                client: child.client,
                tools: ReadOnlyTools.all(secretPatterns: settings.secretFilePatterns),
                workspace: workspace,
                configuration: configuration)
            self.localSession = helperSession
            if self.stopRequested {
                self.localSession = nil
                self.endBeforeStarting()
                return
            }
            if self.stopRequested { await helperSession.stop() }
            let stream = await helperSession.send(
                trimmed + "\n\nEnd with a self-contained report: what you found, with file paths as path:line. Quote the evidence you rely on.")
            for await event in stream { self.handle(event) }
            self.flush()
            self.localSession = nil
            self.currentRun = nil
            self.isRunning = false
            self.isAwaitingUser = false
            self.status = nil
            if let session = self.session {
                persist(items: await session.items, checkpoints: await session.checkpoints.snapshot())
            } else if let restoredItems = self.restoredItems {
                persist(items: restoredItems, checkpoints: restoredRuns)
            }
            self.onRunFinished?()
            self.drainQueue()
        }
    }

    // MARK: - Queued messages

    /// Writes a message while a run is going. It joins the conversation at the model's next turn.
    func enqueue(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !trimmed.isEmpty else {
            return
        }
        queue.append(QueuedMessage(text: trimmed))
        draft = ""
        promptRecall.reset()
    }

    /// Takes a message back out of the queue.
    func removeQueued(_ id: UUID) {
        queue.removeAll { $0.id == id }
    }

    /// Changes a message that is still waiting. False when it has already gone to the model (the queue is
    /// emptied at a turn boundary), so the caller can keep the edit elsewhere. An edit that leaves nothing
    /// takes the message back.
    @discardableResult
    func updateQueued(_ id: UUID, text: String) -> Bool {
        guard let index = queue.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { queue.remove(at: index) } else { queue[index].text = trimmed }
        return true
    }

    /// An edit to a queued message that was delivered while it was being written: it goes into the message
    /// field when that is empty. False when the field has text, which is never replaced.
    func keepEditOfDeliveredMessage(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        draft = trimmed
        promptRecall.reset()
        return true
    }

    /// Called by the session at a turn boundary: moves the queue into the transcript, resolving each
    /// message's `@` mentions, and returns what the model is to be sent.
    private func deliverQueued(itemCount: Int) async -> [String] {
        guard !queue.isEmpty, let root = effectiveRoot else {
            return []
        }
        let batch = queue
        queue = []
        flush()
        var texts: [String] = []
        for (offset, message) in batch.enumerated() {
            let resolution = await IDEAgentMentionResolver.resolve(message.text, sources: mentionSources(root: root, typed: message.text))
            noteBrowserNotesSent(resolution)
            var entry = IDEAgentEntry(kind: .user, text: message.text)
            entry.itemIndex = itemCount + offset
            entry.attachments = resolution.attachments.map(\.summary)
            append(entry)
            for (mention, reason) in resolution.unresolved {
                if reason == "no such file", !mention.contains("/"), !mention.contains(".") { continue }
                appendNotice("Could not attach \(mention): \(reason.trimmingCharacters(in: CharacterSet(charactersIn: "."))).")
            }
            for attachment in resolution.attachments {
                if let read = attachment.readFile { await session?.recordRead(path: read.path, text: read.text) }
            }
            texts.append(message.text + resolution.modelBlock)
        }
        return texts
    }

    // MARK: - Permissions

    /// The files' rules and this chat's own, merged.
    private func currentRules(root: URL?) -> PermissionRules {
        var rules = IDEAgentPermissionFiles.load(projectRoot: root, appFile: appPermissionsFile).merged(with: chatRules).merged(with: runRules)
        if settings.browserToolsEnabled {
            // This Mac's own pages are readable without a card; a deny or ask rule of the user's still wins.
            for rule in IDEBrowserInspectTool.loopbackRules { rules.add(rule, to: .allow) }
        }
        if settings.memoryEnabled, !settings.saveMemoriesWithoutAsking {
            // Saving a memory asks first. (An untrusted run asks even without this rule.)
            rules.add(PermissionRule(tool: "remember"), to: .ask)
        }
        return rules
    }

    /// Changes the mode for the calls that follow, mid-run if need be.
    func setMode(_ newMode: PermissionMode) {
        guard newMode != mode else {
            return
        }
        mode = newMode
        if let session { Task { await session.setMode(newMode) } }
        if let acpSession {
            Task {
                await acpSession.setMode(newMode)
                await self.applyAgentMode(for: newMode, session: acpSession)
            }
        }
    }

    func cycleMode() { setMode(mode.next) }

    /// What the approval card's extra buttons do, besides running this one call.
    enum ApprovalShortcut {
        /// "Allow … in this chat": a rule that ends with the chat.
        case allowForChat(PermissionRule)
        /// "Always allow … in this project": written to `.umbra/settings.local.json`.
        case allowInProject(PermissionRule)
        /// "Accept all edits in this chat".
        case acceptEdits
    }

    /// Approves the call and applies the shortcut. A rule that cannot be saved is reported, and the
    /// call is still approved: the user asked for this run too.
    func approve(callID: String, child: String? = nil, shortcut: ApprovalShortcut) {
        switch shortcut {
        case .allowForChat(let rule):
            chatRules.add(rule, to: .allow)
            pushRules()
        case .allowInProject(let rule):
            saveProjectRule(rule)
        case .acceptEdits:
            setMode(.acceptEdits)
        }
        decide(callID: callID, child: child, .approve)
    }

    private func saveProjectRule(_ rule: PermissionRule) {
        guard let root = effectiveRoot,
              let file = IDEAgentPermissionFiles.file(for: .project, projectRoot: root, appFile: appPermissionsFile)
        else { return appendError("Open a project folder first; rules are saved in the project.") }
        let existed = FileManager.default.fileExists(atPath: file.path)
        do {
            try IDEAgentPermissionFiles.add(rule, to: .allow, in: file)
            var notice = "Saved \(rule) to \(IDEAgentPermissionFiles.projectLocalPath)."
            if !existed {
                let added = host?.agentOfferGitignore(IDEAgentPermissionFiles.projectLocalPath) == true
                notice += added
                    ? " Added it to .gitignore."
                    : " It is your own file: add it to .gitignore if the project is shared."
            }
            appendNotice(notice)
            pushRules()
        } catch {
            appendError("Could not save the rule: \(error.localizedDescription)")
            chatRules.add(rule, to: .allow)
            pushRules()
        }
    }

    private func pushRules() {
        guard let root = effectiveRoot else {
            return
        }
        let rules = currentRules(root: root)
        if let session { Task { await session.setRules(rules) } }
        if let acpSession { Task { await acpSession.setRules(rules) } }
    }

    // MARK: - Loop

    /// A `/loop` repetition: resends a prompt on a timer, one run at a time, while the app is open.
    /// A schedule that survives quitting needs a launchd job and the headless CLI instead.
    private var loopTask: Task<Void, Never>?
    private var loopPrompt = ""
    private var loopInterval: TimeInterval = 0
    private var loopRunsLeft = 0

    /// Whether a `/loop` repetition is going. Shown nowhere yet; the transcript's notices say so.
    var isLooping: Bool { loopTask != nil }

    /// The default when `/loop` names no count.
    static let defaultLoopRuns = 10

    static func loopStartNotice(interval: TimeInterval, prompt: String, maxRuns: Int) -> String {
        "Looping every \(IDEAgentLoopInterval.describe(interval)): “\(firstLine(of: prompt, limit: 80))” — up to \(maxRuns) \(maxRuns == 1 ? "run" : "runs"). Stop ends the loop."
    }

    func startLoop(interval: TimeInterval, prompt: String, maxRuns: Int) {
        stopLoop(silent: true)
        guard host != nil, effectiveRoot != nil else {
            appendNotice("Loop needs an open project first: the agent works inside one.")
            return
        }
        guard hasConsent else {
            appendNotice("Loop needs the agent's disclosure first.")
            return
        }
        loopPrompt = prompt
        loopInterval = interval
        loopRunsLeft = maxRuns
        appendNotice(Self.loopStartNotice(interval: interval, prompt: prompt, maxRuns: maxRuns))
        loopTask = Task { [weak self] in await self?.runLoop() }
    }

    func stopLoop(silent: Bool = false) {
        guard loopTask != nil else {
            return
        }
        loopTask?.cancel()
        loopTask = nil
        if !silent { appendNotice("Loop stopped.") }
    }

    private func runLoop() async {
        while loopTask != nil, loopRunsLeft > 0 {
            try? await Task.sleep(for: .milliseconds(Int(loopInterval * 1_000)))
            guard loopTask != nil, !Task.isCancelled else { break }
            // One run at a time: while a run is going or an approval is waiting, wait for the
            // next tick instead of queueing behind it.
            if isRunning || isAwaitingUser { continue }
            loopRunsLeft -= 1
            submit(text: loopPrompt)
            guard isRunning else {
                // Consent was withdrawn or the project closed mid-loop: end it instead of spinning.
                stopLoop(silent: true)
                appendNotice("Loop stopped: the prompt could not be sent.")
                break
            }
            while isRunning, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            if Task.isCancelled { break }
            if !loopShouldContinue() { break }
        }
        if loopTask != nil {
            stopLoop(silent: true)
            if loopRunsLeft <= 0 { appendNotice("Loop finished its runs.") }
        }
    }

    /// Whether the loop carries on after the run that just ended.
    private func loopShouldContinue() -> Bool {
        switch lastEnding {
        case nil, .completed:
            return loopRunsLeft > 0
        case .stopped:
            appendNotice("Loop stopped.")
            return false
        case .budget:
            appendNotice("Loop stopped: the run reached its token, time or cost budget.")
            return false
        case .failed, .contentFiltered, .degenerateOutput, .lengthLimit, .iterationCap, .repeatedCall:
            if let ending = lastEnding,
               let message = IDEAgentToolSummary.endingMessage(ending, iterationLimit: settings.iterationCap) {
                appendNotice("Loop stopped: \(message.text)")
            } else {
                appendNotice("Loop stopped.")
            }
            return false
        }
    }

    /// Cancels the stream and running tools. The run ends with a "Stopped." notice and the next
    /// message continues the conversation.
    func stop() {
        stopLoop()
        shellTask?.cancel()
        // A run still being set up (the session, a local model loading) has no session to stop yet: the run
        // looks at this before it starts. (Not Task cancellation: that would also end the loop that reads
        // the run's events, and the run's ending would never reach the transcript.)
        stopRequested = true
        cancelElicitations()
        // Stop ends everything, the helpers a finished turn left working included.
        guard isRunning else {
            return stopLingeringSubagents()
        }
        if let session { Task { await session.stop() } }
        if let localSession { Task { await localSession.stop() } }
        if let acpSession {
            let transport = acpTransport
            let children = subagents.live.filter(\.isExternal)
            Task {
                for child in children { await acpSession.stopChild(sessionID: child.id) }
                await acpSession.stop()
                // Grace period, then the process group is killed (plan step 5).
                try? await Task.sleep(for: .seconds(2))
                // The children go with it: stopped, not merely unheard of.
                if self.acpSession === acpSession { self.subagents.settle(where: \.isExternal, to: .cancelled) }
                transport?.terminate()
            }
        }
    }

    /// Empties the conversation in place, under a new identity. The one being left stays in the history.
    func reset() {
        stopLoop(silent: true)
        endSession()
        installRepositories([])
        delegation = nil
        // The checkout stays: a cleared thread keeps working in its worktree, and one whose worktree failed
        // stays unable to send rather than falling back to the main tree. `leaveCheckout()` ends both.
        changingWorktree = false
        entries = []
        subagents = IDEAgentSubagents()
        openSubagentID = nil
        jobs.reset()
        recentRuns = []
        usage = TokenUsage()
        usageByModel = [:]
        cost = 0
        todos = []
        restoredTodos = []
        status = nil
        retryState = nil
        restoredItems = nil
        restoredChildren = []
        chatRules = PermissionRules()
        queue = []
        checkpointLog = nil
        restoredRuns = []
        lastSavedCheckpoints = []
        conversationID = UUID()
        createdAt = Date()
        pendingLoadID = nil
        summaryTitle = nil
        customTitle = nil
        isAwaitingUser = false
        contextTokens = nil
        // A new conversation is a new external session too.
        lastACPSessionID = nil
        acpLaunchFingerprint = nil
        acpExplainedSessionID = nil
        acpExplainedFreshSession = false
        acpOwesHandoff = false
        carriedTurns = []
        conversationArchive = []
        fileClaims?.release(tab: id)
    }

    var isEmpty: Bool { entryCount == 0 && pendingLoadID == nil }

    private static let maxTitleLength = 36

    /// What the tab says: the user's name for it, else the first message, else what was saved.
    var title: String {
        if let customTitle, !customTitle.isEmpty {
            return customTitle
        }
        return firstPromptTitle ?? summaryTitle ?? "New Chat"
    }

    /// The first non-empty line, cut to `limit` characters.
    static func firstLine(of text: String, limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }

    static func title(fromMessage text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > maxTitleLength else {
            return trimmed.isEmpty ? "New Chat" : trimmed
        }
        return String(trimmed.prefix(maxTitleLength - 1)) + "…"
    }

    /// Shows a saved conversation without reading it yet.
    func showPending(id: UUID, title: String) {
        conversationID = id
        pendingLoadID = id
        summaryTitle = title
    }

    /// A pending conversation that turned out to be gone becomes an empty chat.
    func dropPending() {
        pendingLoadID = nil
        summaryTitle = nil
        conversationID = UUID()
    }

    /// The history without the items only the model that wrote them may be sent back, with the positions
    /// recorded on the user messages moved to match.
    private func droppingOpaque(_ items: [ConversationItem]) -> [ConversationItem] {
        var removedBefore = 0
        var moved: [Int: Int] = [:]
        var kept: [ConversationItem] = []
        for (index, item) in items.enumerated() {
            if case .opaque = item {
                removedBefore += 1
            } else {
                moved[index] = index - removedBefore
                kept.append(item)
            }
        }
        for index in entries.indices {
            if let old = entries[index].itemIndex { entries[index].itemIndex = moved[old] }
        }
        return kept
    }

    // MARK: - Saving and loading

    /// Replaces the conversation with a saved one.
    func load(_ snapshot: SessionSnapshot) {
        guard !isRunning else {
            return
        }
        stopLoop(silent: true)
        endSession()
        let saved = IDEAgentSavedTranscript.decode(snapshot.host)
        conversationArchive = saved.conversationArchive
        delegation = saved.delegation
        if let delegation { mode = delegation.branch == nil ? .plan : .acceptEdits }
        installRepositories(saved.repositories)
        rootOverride = saved.chatRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let blobs = checkpointBlobs()
        entries = saved.entries.compactMap { $0.restoredEntry(blobs: blobs) }
        // A chat saved mid-run (an interrupted run) can hold calls that never finished.
        IDEAgentEntry.settlingUnfinishedCalls(&entries)
        restoreSubagents(snapshot.host, blobs: blobs)
        let activity = IDEAgentSavedTranscript.activity(in: snapshot.host)
        jobs.reset(to: activity.jobs)
        recentRuns = Array(activity.runs.filter { $0.conversationID == snapshot.id }.prefix(8))
        restoredRuns = saved.checkpoints
        lastSavedCheckpoints = saved.checkpoints
        checkpointLog = nil
        cost = saved.cost
        todos = saved.todos
        restoredTodos = saved.todos
        usage = snapshot.totalUsage
        // The saved split, or for a file from before it was saved, the whole total on the current model
        // so the split still adds up to it.
        usageByModel = !saved.usageByModel.isEmpty ? saved.usageByModel
            : snapshot.totalUsage == TokenUsage() ? [:] : [effectiveChoice.model: snapshot.totalUsage]
        // Provider items only the model that produced them may be sent back; the transcript is enough.
        restoredItems = droppingOpaque(snapshot.items)
        // Idle subagents come back with the conversation, so `session:` continues them by id.
        restoredChildren = snapshot.children
        let identity = LoadedIdentity(
            customTitle: saved.customTitle,
            modelChoice: saved.modelChoice,
            acpPinnedNative: saved.acpPinnedNative,
            acpPinnedAgentID: saved.acpPinnedAgentID,
            acpSessionID: saved.acpSessionID,
            acpLaunchFingerprint: saved.acpLaunchFingerprint,
            runInProgress: saved.runInProgress,
            queued: saved.queued)
        applyLoadedIdentity(snapshot, saved: identity, blobs: blobs)
    }

    /// The identity and ACP pin saved with a chat, plus whether a run was cut off.
    private struct LoadedIdentity {
        var customTitle: String?
        var modelChoice: IDEAIModelChoice?
        var acpPinnedNative: Bool
        var acpPinnedAgentID: UUID?
        var acpSessionID: String?
        var acpLaunchFingerprint: String?
        var runInProgress: Bool
        var queued: [String]
    }

    /// Restores the saved chat's identity and ACP pin, then an interrupted run, once the transcript is in place.
    private func applyLoadedIdentity(
        _ snapshot: SessionSnapshot, saved: LoadedIdentity, blobs: IDEAgentCheckpointBlobs?
    ) {
        chatRules = PermissionRules()
        conversationID = snapshot.id
        createdAt = snapshot.createdAt
        pendingLoadID = nil
        contextTokens = nil
        summaryTitle = snapshot.title
        customTitle = saved.customTitle
        modelChoice = saved.modelChoice
        if saved.acpPinnedNative {
            acpPin = .native
        } else if let id = saved.acpPinnedAgentID {
            acpPin = IDEACPBinding(agentID: id)
        } else {
            acpPin = nil
        }
        acpLiveState = .idle
        lastACPSessionID = IDEACPSessionResume.normalizedSessionID(saved.acpSessionID)
        acpLaunchFingerprint = saved.acpLaunchFingerprint
        acpExplainedSessionID = nil
        acpExplainedFreshSession = false
        acpOwesHandoff = false
        carriedTurns = []
        status = nil
        if saved.runInProgress {
            recoverInterruptedChanges(blobs: blobs)
            if saved.acpPinnedAgentID != nil || saved.acpSessionID != nil {
                restoreInterruptedACPRun(queued: saved.queued)
            } else {
                restoreInterruptedRun(queued: saved.queued)
            }
        }
    }

    private func recoverInterruptedChanges(blobs: (any CheckpointBlobStore)?) {
        let displayed = Set(entries.compactMap(\.run))
        for run in restoredRuns where !run.isReverted && !displayed.contains(run.id) {
            let changes = run.changes.compactMap { change -> IDEAgentFileChange? in
                guard change.lastWrittenHash != nil || change.isDeletion == true else {
                    return nil
                }
                let original = blobs?.get(run: run.id, path: change.path)
                guard change.isCreation || original != nil else {
                    return nil
                }
                return IDEAgentFileChange(path: change.path, original: original, isDeletion: change.isDeletion == true)
            }
            guard !changes.isEmpty else { continue }
            var entry = IDEAgentEntry(kind: .changes, text: "")
            entry.run = run.id
            entry.fileChanges = changes
            append(entry)
        }
    }

    /// An ACP run that was cut off. The transcript stays. Resume is not offered: sending the old
    /// prompt again, on top of a restored remote session, would run it twice.
    private func restoreInterruptedACPRun(queued: [String]) {
        append(.init(
            kind: .notice,
            text: "The last run was interrupted when Umbra closed. This transcript was kept. The next message restores the remote session when the agent supports it, and does not send these messages again."))
        if !queued.isEmpty {
            let text = queued.joined(separator: "\n\n")
            draft = draft.isEmpty ? text : draft + "\n\n" + text
        }
        persist(items: restoredItems ?? [], checkpoints: restoredRuns)
    }

    /// The saved file says a run was going and never ended. Its finished steps are in the history; say so,
    /// offer to carry on (never automatically: edits apply without asking, so the user decides), give back
    /// the messages that were waiting, and write the file again without the mark, so this appears once.
    private func restoreInterruptedRun(queued: [String]) {
        var notice = IDEAgentEntry(
            kind: .error,
            text: "The last run was interrupted when Umbra closed. The steps above were saved; Resume carries on from them.")
        notice.canResume = true
        entries.append(notice)
        if !queued.isEmpty {
            let text = queued.joined(separator: "\n\n")
            draft = draft.isEmpty ? text : draft + "\n\n" + text
        }
        persist(items: restoredItems ?? [], checkpoints: restoredRuns)
    }

    /// The originals of the files agents changed, on disk beside this project's conversations.
    private func checkpointBlobs() -> IDEAgentCheckpointBlobs? {
        guard let store, let root = effectiveRoot else {
            return nil
        }
        return IDEAgentCheckpointBlobs(store: store, projectRoot: root.path)
    }

    private func ensureCheckpointLog() async -> CheckpointLog {
        if let checkpointLog {
            return checkpointLog
        }
        let log = CheckpointLog(blobs: checkpointBlobs())
        await log.restore(restoredRuns)
        checkpointLog = log
        return log
    }

    /// `interrupted` marks a save made while a run is going: if it is the last write, the run was cut off.
    /// Then `entries` is the transcript as of the last finished step, and the queue is kept with it.
    private func persist(
        items: [ConversationItem], checkpoints: [RunSnapshot], entries savedEntries: ArraySlice<IDEAgentEntry>? = nil,
        interrupted: Bool = false, children: [ChildSnapshot]? = nil
    ) {
        guard let store, let root = host?.agentProjectRoot, !items.isEmpty || !jobs.all.isEmpty || !recentRuns.isEmpty else {
            return
        }
        lastSavedCheckpoints = checkpoints
        let snapshot = SessionSnapshot(
            id: conversationID, projectRoot: root.path, title: customTitle ?? (items.isEmpty ? title : SessionStore.title(from: items)),
            createdAt: createdAt, updatedAt: Date(), items: items, totalUsage: usage,
            host: IDEAgentSavedTranscript.encode(
                entries: savedEntries.map(Array.init) ?? entries, cost: cost, todos: todos, customTitle: customTitle,
                checkpoints: checkpoints, modelChoice: modelChoice,
                runInProgress: interrupted, queued: queue.map(\.text),
                chatRoot: rootOverride?.path, repositories: repositoryScope?.repositories,
                acpPinnedAgentID: acpPin?.agentID,
                acpPinnedNative: acpPin != nil && acpPin?.agentID == nil,
                acpSessionID: lastACPSessionID, acpLaunchFingerprint: acpLaunchFingerprint,
                conversationArchive: conversationArchive, usageByModel: usageByModel,
                subagents: subagents.all, jobs: jobs.saved,
                recentRuns: isRunning ? receipts(outcome: "Interrupted", at: Date()) : recentRuns,
                delegation: delegation),
            children: children ?? restoredChildren)
        // A write failure only costs the history; it is not worth interrupting the user for.
        try? store.save(snapshot)
        // The originals are kept for the newest runs of the project; this chat's own are never the ones to go.
        // (Not on a save in the middle of a run: it comes every few seconds and the end of the run prunes.)
        if !interrupted {
            let reviewIDs = entries.filter(\.isReviewOnly).compactMap(\.run)
            checkpointBlobs()?.prune(keeping: Set(checkpoints.map(\.id)).union(reviewIDs))
        }
        onPersisted?()
    }

    /// The session as `/export json` writes it (scrubbed of secrets, without the host blob at
    /// encode time): the live session's items and children, else what was restored from disk.
    /// The items are empty when the chat has sent nothing yet.
    func exportSnapshot() async -> SessionSnapshot {
        let items = await session?.items ?? restoredItems ?? []
        let children = await session?.childSnapshots() ?? restoredChildren
        let root = effectiveRoot?.path ?? ""
        return SessionSnapshot(
            id: conversationID, projectRoot: root,
            title: customTitle ?? SessionStore.title(from: items),
            createdAt: createdAt, updatedAt: Date(), items: items, totalUsage: usage,
            host: nil, children: children)
    }

    /// Names the tab. A saved conversation is saved again so the name outlives the window.
    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customTitle = trimmed.isEmpty ? nil : String(trimmed.prefix(80))
        Task {
            if let session {
                persist(items: await session.items, checkpoints: await session.checkpoints.snapshot())
            } else if let restoredItems {
                persist(items: restoredItems, checkpoints: restoredRuns)
            }
        }
    }

    /// Cancels the run and drops the session. A session that outlives its window would keep the
    /// workspace alive through its tools.
    func teardown() {
        stopLoop(silent: true)
        saveInterrupted()
        release()
    }

    /// The first half of closing a tab that can still be undone: a loop ends, a run is stopped as Stop would
    /// (so it ends with its "Stopped." notice and is saved), and its file claims go at once. The session stays,
    /// so Undo brings back a chat that works; `release()` drops it when the undo window passes.
    func stopForClose() {
        stopLoop(silent: true)
        if isRunning || shellTask != nil || !lingeringSubagents.isEmpty { stop() }
        fileClaims?.release(tab: id)
    }

    /// The second half of closing: drops the session and the window. Nothing runs after it.
    func release() {
        endSession()
        installRepositories([])
        host = nil
    }

    private func endSession() {
        let old = session
        let oldACP = acpSession
        let oldTransport = acpTransport
        // What children did since their chat's last turn ended is saved only here, if they never finished.
        if !isRunning, oldACP != nil, !subagents.live.isEmpty {
            persist(items: Self.acpItems(entries), checkpoints: lastSavedCheckpoints)
        }
        runTask?.cancel()
        runTask = nil
        flushTask?.cancel()
        flushTask = nil
        pendingText = ""
        pendingOutput = [:]
        pendingChildEvents = []
        settleExternalSubagents()
        jobs.stopAll()
        session = nil
        sessionFingerprint = nil
        acpSession = nil
        acpTransport = nil
        acpFingerprint = nil
        acpLiveState = .idle
        acpAvailableModes = []
        acpCurrentModeID = nil
        acpConfigOptions = []
        acpAgentName = nil
        invalidateACPHeader()
        cancelElicitations()
        isRunning = false
        isAwaitingUser = false
        runRules = PermissionRules()
        fileClaims?.release(tab: id)
        Task { await old?.stop() }
        retireACPProcess(session: oldACP, transport: oldTransport)
    }

    // MARK: - Session

    /// The window's servers for this chat, started now if they are not running.
    func prepareMCP(_ mcp: IDEMCPManager, root: URL, host: any IDEAgentHost) async -> IDEMCPManager.Prepared {
        await mcp.prepare(
            root: root, provider: effectiveChoice.provider.rawValue,
            confirm: { [weak host] servers in await host?.agentConfirmMCPServers(servers) ?? [] },
            willStart: { [weak self] in self?.status = "Starting MCP servers…" })
    }

    /// What a start of the servers has to say in the transcript.
    func appendMCPNotices(_ prepared: IDEMCPManager.Prepared) {
        for notice in prepared.notices { appendNotice(notice) }
        for target in prepared.signIns {
            var entry = IDEAgentEntry(kind: .notice, text: "MCP server “\(target.name)” needs you to sign in.")
            entry.mcpSignIn = target
            append(entry)
        }
    }

    /// The notice's button. The server's tools are offered from the next message.
    func signInToMCP(_ target: IDEMCPSignInTarget, entryID: IDEAgentEntry.ID) async {
        guard let mcp else {
            return
        }
        let signedIn = await mcp.signIn(target)
        if signedIn {
            if let index = entries.firstIndex(where: { $0.id == entryID }) { entries[index].mcpSignIn = nil }
            appendNotice("Signed in to “\(target.name)”. Its tools are offered from your next message.")
        } else if let problem = mcp.signInErrors[target.key] {
            appendNotice("Could not sign in to “\(target.name)”: \(problem)")
        }
    }

    /// Drops the "Starting…" line of a start that no run followed.
    func clearStatusUnlessRunning() {
        if !isRunning { status = nil }
    }

    private func currentSession(root: URL, host: any IDEAgentHost) async throws -> AgentSession {
        if let repositoryScope { return try await repositorySession(repositoryScope, root: root, host: host) }
        // Skills are in the tool list, so a changed one starts a new session (which keeps the conversation).
        let skills = commandCatalog.map(\.skillCatalog).flatMap { $0.modelSkills.isEmpty ? nil : $0 }
        // Likewise the subagents `task` offers: the list is in the tool's description. The
        // built-in helper agents (`local-explore`, `local-digest`) join only when a helper model
        // is set and passes the gate; their `model: helper` then resolves.
        let baseAgents = commandCatalog?.agentCatalog ?? .builtIn
        // One MLX model stays resident: a helper on MLX while the chat is also MLX uses the same
        // model, else the helper is off for this chat (the `/local` command refuses the same way).
        let helperClashesMLX: Bool = {
            guard let helper = settings.helperChoice else {
                return false
            }
            return helper.provider == .mlx && effectiveChoice.provider == .mlx && helper.model != effectiveChoice.model
        }()
        let helperReady = settings.helperChoice != nil
            && settings.clientFactory().helperIssue() == nil && !helperClashesMLX
        let agents = helperReady ? baseAgents.withLocalHelpers() : baseAgents
        // MCP servers start here, on the first message that needs them, and may ask about the project's
        // own first. Their tools are fixed for the life of the hub, and its fingerprint is in the session's.
        var mcpTools: [any AgentTool] = []
        var mcpFingerprint = ""
        if delegation == nil, let mcp {
            let prepared = await prepareMCP(mcp, root: root, host: host)
            if let hub = prepared.hub {
                mcpTools = await hub.tools
                mcpFingerprint = await hub.fingerprint
            }
            appendMCPNotices(prepared)
            // A restarted hub with the same tools must not leave the session holding the old one's.
            if let hub = prepared.hub, !mcpTools.isEmpty { mcpFingerprint += "|\(ObjectIdentifier(hub).hashValue)" }
        }
        // Memory loads once, at session start: a write never changes the live request, and shows
        // from the next session on (whose fingerprint then differs).
        let memoryDirectory = (settings.memoryEnabled ? store : nil)?.projectDirectory(for: root.path)
        let memoryText = memoryDirectory.flatMap { ProjectMemory.load(at: $0) }
        let choice = effectiveChoice
        // Read the login shell's PATH now, so the first command does not wait for zsh to start.
        Task { await IDELoginShellPath.shared.warm() }
        // Hooks load with the rules, from the same files. A project's block runs only after the
        // user approves exactly it; a changed block asks again.
        let hookEntries = delegation == nil ? IDEAgentHookFiles.load(projectRoot: root, appFile: appPermissionsFile) : []
        let trustedHooks = await IDEAgentHookConsent.resolve(
            entries: hookEntries, trust: hookTrust) { [weak host, hookEntries] in
                await host?.agentConfirmToolHooks(hookEntries.filter { $0.origin != .app }) ?? false
            }
        // A session about to be handed this chat's earlier messages (`nativeHandoff`) gets `read_conversation`
        // over them, so the archive is fixed now, before the tool list is.
        if conversationArchive.isEmpty {
            let known = await session?.items ?? restoredItems ?? []
            if !Self.holdsConversation(known) {
                conversationArchive = ConversationHandoff.readable(pendingHandoffTurns(before: nil))
            }
        }
        let fingerprint = settings.fingerprint(for: choice) + "|" + root.path + "|" + String(host.agentIsGradleProject) + String(host.agentIsMavenProject) + "|" + (skills?.fingerprint ?? "")
            + "|" + agents.fingerprint + "|" + mcpFingerprint + "|" + ProjectMemory.fingerprint(of: memoryText)
            + "|" + IDEAgentHookTrust.fingerprint(of: hookEntries) + (conversationArchive.isEmpty ? "" : "|conversation-archive")
        if let session, sessionFingerprint == fingerprint {
            return session
        }

        let client = modelChoice == nil ? try clientFactory(settings) : try choiceClientFactory(settings, choice)
        // A settings change keeps the conversation, minus provider items that only the old model
        // or endpoint may be sent back.
        var history: [ConversationItem] = []
        if let previous = session {
            history = droppingOpaque(await previous.items)
        } else if let restored = restoredItems {
            history = restored
        }
        restoredItems = nil
        let box = IDEAgentHostBox(host)
        let writeFlag = self.writeFlag
        let workspace = IDEAgentWorkspace(root: root, box: box, isolated: rootOverride != nil) { [weak self] path, before, after in
            // Read now, while the write is happening: a revert is over by the time the main actor gets to it.
            let isRevert = writeFlag.isReverting
            Task { @MainActor in self?.noteAgentWrite(path: path, before: before, after: after, isRevert: isRevert) }
        }
        agentWorkspace = workspace
        if let delegation {
            let configuration = AgentConfiguration(
                model: choice.model,
                systemPrompt: SystemPrompt.make(projectRoot: workspace.rootPath, mode: mode)
                    + "\nYou are a delegated worker. Use only the available file tools. End with a self-contained report citing paths.",
                reasoningEffort: choice.effectiveReasoningEffort,
                maxIterations: settings.iterationCap,
                contextWindow: settings.contextWindow(for: choice),
                mode: mode, permissions: currentRules(root: root),
                secretPatterns: SecretFilePolicy.patterns(from: settings.secretFilePatterns),
                maxRunTokens: settings.maxRunTokens > 0 ? settings.maxRunTokens : nil,
                maxRunSeconds: settings.maxRunSeconds > 0 ? TimeInterval(settings.maxRunSeconds) : nil,
                runIsOverCost: settings.runIsOverCost(for: choice)) { IDEAgentOutputScrubber.shape($0) }
            var tools = ReadOnlyTools.all(secretPatterns: settings.secretFilePatterns)
            if delegation.branch != nil, rootOverride != nil { tools += EditingTools.all() }
            let worker = AgentSession(client: client, tools: tools, workspace: workspace,
                                      configuration: configuration, history: history, checkpoints: await ensureCheckpointLog())
            session = worker
            sessionFingerprint = fingerprint
            return worker
        }
        let support = IDEAgentCommandSupport(root: root, box: box, jobs: jobs)
        var tools: [any AgentTool] = ReadOnlyTools.all(secretPatterns: settings.secretFilePatterns)
            + [IDEShowFileTool(root: root, box: box)]
        if !conversationArchive.isEmpty {
            let archive = conversationArchive
            tools.append(ReadConversationTool { archive })
        }
        if let search = IDEAgentWebSearch.tool(settings: settings) { tools.append(search) }
        if settings.webFetchEnabled { tools.append(WebFetchTool()) }
        if settings.browserToolsEnabled, let info = host.agentBrowserTab?.browserPageInfo {
            let access = IDEAgentBrowserAccess(host: host, info: info, owner: self)
            tools.append(IDEBrowserInspectTool(access: access))
            tools.append(IDEBrowserActTool(access: access))
        }
        // The sandbox choice is per session: resolved here, so a mid-run toggle flip never
        // touches the live run (and the fingerprint above starts a new session for it).
        let sandbox: IDEAgentSandboxChoice? = if settings.sandboxCommands, IDEAgentSandbox.isAvailable {
            IDEAgentSandboxChoice(profile: IDEAgentSandboxProfile.make(
                projectRoot: root.path, secretGlobs: settings.secretFilePatterns,
                blockNetwork: settings.sandboxBlockNetwork))
        } else {
            nil
        }
        tools += EditingTools.all()
            + [IDERunCommandTool(
                support: support, sandbox: sandbox, isGradleProject: host.agentIsGradleProject,
                isMavenProject: host.agentIsMavenProject)]
        if host.agentIsGradleProject { tools += [IDEGradleTool(support: support), IDERunTestsTool(support: support)] }
        if host.agentIsMavenProject { tools += [IDEMavenTool(support: support), IDERunTestsTool(support: support, isMaven: true)] }
        if !host.agentProjectTaskNames().isEmpty {
            tools.append(IDEProjectTaskTool(host: box))
        }
        // `explore` runs on the helper model when one is set and passes the gate; `task` agents
        // name theirs in `model:`. A saved choice that stopped passing (a deleted model, a window
        // below the floor) is ignored with a notice, and children fall back to the main model.
        let resolver = settings.clientFactory()
        // The clash wins over the gate: it applies however the helper otherwise fares.
        let helperIssue = helperClashesMLX
            ? "Helper model “\(settings.helperChoice?.model ?? "")” is not usable: it is a different on-device model than this chat's, and only one stays loaded. Explore and summaries run on the main model."
            : resolver.helperIssue()
        if settings.helperChoice != nil, let helperIssue {
            append(.init(kind: .notice, text: helperIssue))
        }
        let helperOK = settings.helperChoice != nil && helperIssue == nil
        let exploreModel: String? = helperOK ? "helper" : nil
        tools += [TodoTool(), AskUserTool(), ExitPlanModeTool(), ExploreTool(model: exploreModel), TaskTool(catalog: agents)]
        if let memoryDirectory { tools.append(RememberTool(memoryDirectory: memoryDirectory)) }
        var git = IDEAgentGitSource(
            projectRoot: root, secretPatterns: SecretFilePolicy.patterns(from: settings.secretFilePatterns)) { await box.read(default: [:]) { $0.agentUnsavedBuffers() } }
        git.runner = await box.gitRunner()
        git.confirmTrust = { await box.confirmGitTrust($0) }
        if await GitRepository.discover(from: root, runner: git.runner) != nil {
            tools += [
                IDEGitStatusTool(source: git), IDEGitDiffTool(source: git),
                IDEGitLogTool(source: git), IDEGitCommitTool(source: git), IDEGitBranchTool(source: git)
            ]
        }
        // A worktree chat has no index of its own; the window's would name files outside it.
        if rootOverride == nil, let navigator = host.agentJavaNavigator() {
            let lineText: @Sendable (URL, Int) async -> String? = { url, line in await box.lineText(url: url, line: line) }
            // Name search leads: it needs no file, so it is where a question about code starts.
            if let search = host.agentSymbolSearch() {
                tools += [
                    IDEFindSymbolTool(search: search),
                    IDEExploreSymbolTool(search: search, navigator: navigator, lineText: lineText)
                ]
            }
            tools += [
                IDEGoToDefinitionTool(navigator: navigator, lineText: lineText),
                IDEFindUsagesTool(navigator: navigator, lineText: lineText)
            ]
            if let hover = host.agentHoverEngine() {
                tools.append(IDEHoverTool(engine: hover))
            }
            if let renamer = host.agentRenameProvider() {
                tools.append(IDERenameSymbolTool(renamer: renamer, lineText: lineText))
            }
        }
        if let skills { tools.append(SkillTool(catalog: skills)) }
        tools.append(IDEDiagnosticsTool(
            problems: { await box.read(default: []) { $0.agentProblems() } },
            fresh: { await box.freshProblems(relativePaths: $0) }))
        tools += mcpTools
        let profile = ModelProfile.choose(provider: choice.provider.rawValue, model: choice.model)
        // The blocking gate and the soft nudge are alternatives: the toggle picks the gate.
        let isMaven = host.agentIsMavenProject
        let stopGateOn = settings.runTestsBeforeFinishing && (host.agentIsGradleProject || isMaven)
        var stopGatePolicies: [any TurnPolicy] = stopGateOn
            ? [StopGatePolicy { [support] _ in
                isMaven ? try await Self.runMavenTestsForStopGate(support: support) : try await Self.runTestsForStopGate(support: support)
            }]
            : []
        // User-configured Stop hooks run through their own policy, beside the test gate.
        let stopHookEntries = trustedHooks.filter { $0.event == .stop }
        let hookContext = IDEAgentHookHost.Context(
            sessionID: conversationID.uuidString, root: root,
            environment: await box.commandEnvironment()) { [weak self] text in Task { @MainActor in self?.appendNotice(text) } }
        if !stopHookEntries.isEmpty {
            stopGatePolicies.append(HookStopPolicy(check: IDEAgentHookHost.stopCheck(
                entries: stopHookEntries, context: hookContext)))
        }
        // Output too large to show is kept beside the conversation; the sweep drops what is old.
        let toolOutputs = store.map { savedStore in
            IDEAgentToolOutputs(store: savedStore, projectRoot: root.path, conversationID: conversationID)
        }
        if let toolOutputs {
            let directory = toolOutputs.directory
            Task.detached(priority: .utility) { IDEAgentToolOutputs.sweep(directory: directory) }
        }
        let projectNotes = IDEAgentProjectNotes.load(root: root)
        // `resolver` is the snapshot built above: child sessions resolve their model through it,
        // off the main actor.
        let configuration = AgentConfiguration(
            model: choice.model,
            systemPrompt: SystemPrompt.make(
                projectRoot: workspace.rootPath, notes: projectNotes, mode: mode,
                userNotes: IDEAgentProjectNotes.loadUser(settings: settings), variant: profile.promptVariant,
                memory: memoryText),
            reasoningEffort: choice.effectiveReasoningEffort,
            maxIterations: settings.iterationCap,
            cacheKey: Self.cacheKey(root: root, conversationID: conversationID),
            contextWindow: settings.contextWindow(for: choice),
            compactionThreshold: choice.provider == .ollama ? 0.60 : 0.75,
            mode: mode,
            permissions: currentRules(root: root),
            gate: fileClaims.map { claims in
                IDEAgentClaimsGate(claims: claims, tab: id, checkout: claims === IDEAgentFileClaims.shared ? root : rootOverride) { [weak self] in self?.title ?? "another chat" }
            },
            secretPatterns: SecretFilePolicy.patterns(from: settings.secretFilePatterns),
            pendingMessages: { [weak self] itemCount in await self?.deliverQueued(itemCount: itemCount) ?? [] },
            verifyBeforeStopping: !stopGateOn,
            nudgeAnnouncedActions: true,
            maxRunTokens: settings.maxRunTokens > 0 ? settings.maxRunTokens : nil,
            maxRunSeconds: settings.maxRunSeconds > 0 ? TimeInterval(settings.maxRunSeconds) : nil,
            runIsOverCost: settings.runIsOverCost(for: choice),
            editTolerance: profile.editTolerance,
            policies: stopGatePolicies,
            shapeToolOutput: { IDEAgentOutputScrubber.shape($0) },
            currentInstructions: { IDEAgentProjectNotes.current(root: root) },
            instructionsBaseline: projectNotes,
            toolOutputStore: toolOutputs,
            snapshotter: IDEAgentGitSnapshotter(projectRoot: root, runner: git.runner),
            afterEdit: { paths in await box.problemsAfterEdit(relativePaths: paths, timeout: IDEAgentEditProblems.timeout) },
            toolHooks: trustedHooks.isEmpty ? nil : IDEAgentHookHost(entries: trustedHooks, context: hookContext),
            // Attached images resolve to bytes beside the session when a vision model asks for them.
            loadImages: store.map { store in
                let conversationID = conversationID
                let projectPath = root.path
                return { ids in store.loadImages(ids: ids, sessionID: conversationID, projectRoot: projectPath) }
            },
            makeChildClient: { [resolver] key in try resolver.childClient(for: key) },
            summaryClient: helperOK ? try? resolver.childClient(for: "helper") : nil)
        // Apple's on-device window is small. When the system prompt and tool list alone take more than half of
        // it, the model has no room to read a file, so say so here instead of failing on the first request.
        if let kind = choice.provider.appleKind, let window = settings.appleContextSize(for: kind) {
            let overhead = ContextBudget.tokens(system: configuration.systemPrompt, tools: tools.map(\.definition))
            if overhead > window / 2 {
                throw IDEAgentError.modelWindowTooSmall(
                    model: IDEAIModelNames.display(provider: choice.provider, model: choice.model), window: window, needed: overhead)
            }
        }
        let created = AgentSession(
            client: client, tools: tools, workspace: workspace, configuration: configuration, history: history,
            checkpoints: await ensureCheckpointLog())
        // A restored conversation whose checklist the history no longer shows (compaction) keeps the saved one.
        if !restoredTodos.isEmpty, await created.todoList.items.isEmpty { await created.setTodos(restoredTodos) }
        restoredTodos = []
        // Idle subagents saved with the conversation come back, so `session:` continues them by id.
        if !restoredChildren.isEmpty {
            await created.restoreChildren(restoredChildren, catalog: agents)
            restoredChildren = []
        }
        session = created
        sessionFingerprint = fingerprint
        return created
    }

    /// Stable across launches (`hashValue` is seeded per process, which made it change every time), so
    /// the provider can keep reusing its cache of this conversation's prefix.
    nonisolated static func cacheKey(root: URL, conversationID: UUID) -> String {
        "umbra-agent-\(String(CheckpointLog.hash(of: root.standardizedFileURL.path), radix: 16))-\(conversationID.uuidString)"
    }

    /// The Stop-gate check behind "Run tests before finishing": Gradle `test` through the same
    /// runner the `run_tests` tool uses, summarized the same way. The toggle is the consent to run
    /// them, so no approval card is raised. Anything the gate cannot judge (Gradle not started, the
    /// run refused) skips instead of blocking.
    static func runTestsForStopGate(support: IDEAgentCommandSupport) async throws -> StopGateVerdict {
        await support.box.revealGradle()
        let started = Date()
        let outcome = await support.box.runGradle(tasks: ["test"], options: [], timeout: IDEGradleTool.defaultTimeout)
        switch outcome {
        case .notStarted, .failed:
            return .skip
        case .cancelled:
            // Stop ends the wait; the gate fails open so the run stops instead of continuing.
            throw CancellationError()
        case .timedOut(let partial):
            return .block(reason: gateSummary(
                commandLine: "gradle test", root: support.root, started: started,
                exitCode: nil, stdout: partial.stdout, stderr: partial.stderr, timedOut: true))
        case .finished(let result):
            if result.exitCode == 0 {
                return .pass
            }
            return .block(reason: gateSummary(
                commandLine: "gradle test", root: support.root, started: started,
                exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr, timedOut: false))
        }
    }

    /// The same gate for a Maven project: `mvn test` through the Maven runner.
    static func runMavenTestsForStopGate(support: IDEAgentCommandSupport) async throws -> StopGateVerdict {
        await support.box.revealMaven()
        let started = Date()
        let outcome = await support.box.runMaven(goals: ["test"], options: [], timeout: IDEMavenTool.defaultTimeout)
        func summary(_ result: GradleCommandResult, timedOut: Bool) -> String {
            var input = IDEMavenSummary.Input(
                commandLine: "mvn test", projectRoot: support.root, exitCode: timedOut ? nil : result.exitCode,
                stdout: result.stdout, stderr: result.stderr, duration: Date().timeIntervalSince(started))
            input.timedOut = timedOut
            let directories = IDEMavenSummary.freshTestReportDirectories(under: support.root, since: started)
            if !directories.isEmpty { input.tests = JUnitXMLReportParser.parseReports(in: directories, projectRoot: support.root) }
            return IDEMavenSummary.make(input)
        }
        switch outcome {
        case .notStarted, .failed:
            return .skip
        case .cancelled:
            throw CancellationError()
        case .timedOut(let partial):
            return .block(reason: summary(partial, timedOut: true))
        case .finished(let result):
            return result.exitCode == 0 ? .pass : .block(reason: summary(result, timedOut: false))
        }
    }

    private static func gateSummary(
        commandLine: String, root: URL, started: Date, exitCode: Int32?,
        stdout: String, stderr: String, timedOut: Bool
    ) -> String {
        var input = IDEGradleSummary.Input(
            commandLine: commandLine, projectRoot: root, exitCode: exitCode, stdout: stdout, stderr: stderr,
            duration: Date().timeIntervalSince(started))
        input.timedOut = timedOut
        let directories = IDEGradleSummary.freshTestReportDirectories(under: root, since: started)
        if !directories.isEmpty {
            input.tests = JUnitXMLReportParser.parseReports(in: directories, projectRoot: root)
        } else if stdout.contains("tests completed") || stderr.contains("tests completed") {
            input.tests = JUnitXMLReportParser.parseGradleSummary(stdout + "\n" + stderr)
        }
        return IDEGradleSummary.make(input)
    }

    // MARK: - Saving during a run

    /// Writes down, before the first step, that a run is going. If the app closes or dies now, the
    /// conversation reopens as interrupted (with the message in it) instead of as if it had never been
    /// sent. The end of the run writes the same file again without the mark.
    private func claimRun(session: AgentSession) async {
        stepItems = await session.items
        stepEntryCount = entries.count
        stepCheckpoints = await session.checkpoints.snapshot()
        lastStepSave = Date()
        if let items = stepItems {
            persist(items: items, checkpoints: stepCheckpoints, entries: entries.prefix(stepEntryCount), interrupted: true)
        }
    }

    /// A step finished with no tool call left open: remember it, and save it soon.
    private func noteStep(_ items: [ConversationItem]) {
        flush()
        stepItems = items
        stepEntryCount = entries.count
        guard stepSaveTask == nil else {
            return
        }
        let wait = max(0, Self.stepSaveInterval - Date().timeIntervalSince(lastStepSave))
        stepSaveTask = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled, let self else {
                return
            }
            self.stepSaveTask = nil
            await self.saveStep()
        }
    }

    private func saveStep() async {
        guard isRunning, let session else {
            return
        }
        let checkpoints = await session.checkpoints.snapshot()
        // The run may have ended while the checkpoints were read: its own save is the later one.
        guard isRunning, let items = stepItems else {
            return
        }
        stepCheckpoints = checkpoints
        lastStepSave = Date()
        persist(items: items, checkpoints: checkpoints, entries: entries.prefix(stepEntryCount), interrupted: true)
    }

    /// The window is closing, or the app quitting, in the middle of a run: write the last finished step down
    /// as interrupted before the run is cancelled and the host goes, so the conversation reopens with its
    /// work and a Resume button rather than without the run's latest steps.
    private func saveInterrupted() {
        guard isRunning, !isACPConversation, let items = stepItems else {
            return
        }
        stepSaveTask?.cancel()
        stepSaveTask = nil
        persist(items: items, checkpoints: stepCheckpoints, entries: entries.prefix(stepEntryCount), interrupted: true)
    }

    // MARK: - Events

    private func consume(_ stream: AsyncStream<AgentEvent>, session: AgentSession) async {
        let updates = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isRunning else {
                    return
                }
                let run = self.currentRun
                let changes = await Self.completedChanges(session.checkpoints, run: run)
                let infos = await session.childInfos
                let children = infos.filter(\.isRunning)
                let calls = await session.runningChildCalls
                guard !Task.isCancelled, self.isRunning else {
                    return
                }
                if self.currentRun == run { self.publishLiveChanges(changes) }
                if self.runningChildren != children { self.runningChildren = children }
                if self.runningChildCalls != calls { self.runningChildCalls = calls }
                self.describeNativeSubagents(infos, calls: calls)
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        defer { updates.cancel() }
        await claimRun(session: session)
        for await event in stream { handle(event) }
        updates.cancel()
        guard !Task.isCancelled else {
            return
        }
        flush()
        stepSaveTask?.cancel()
        stepSaveTask = nil
        stepItems = nil
        await appendChangeSummary(for: currentRun, session: session)
        // Read before `isRunning` flips: nothing below may suspend, so a caller that sees the run
        // stopped also sees it saved, marked unread and announced.
        let finalItems = await session.items
        let finalCheckpoints = await session.checkpoints.snapshot()
        let finalChildren = await session.childSnapshots()
        currentRun = nil
        isRunning = false
        isAwaitingUser = false
        status = nil
        runRules = PermissionRules()
        fileClaims?.release(tab: id)
        persist(items: finalItems, checkpoints: finalCheckpoints, children: finalChildren)
        onRunFinished?()
        if let ending = lastEnding {
            let lastAnswer = entries.last { $0.kind == .assistant }?.text ?? ""
            onAttention?(.finished(ending, summary: Self.firstLine(of: lastAnswer, limit: 140)))
        }
        drainQueue()
    }

    /// What was queued and the run did not take: sent as the next message if the run finished, else back in the field.
    private func drainQueue() {
        let texts = queue.map(\.text)
        queue = []
        switch Self.drainAction(queued: texts, ending: lastEnding) {
        case .none:
            break
        case .send(let text):
            submit(text: text)
        case .restore(let text):
            draft = draft.isEmpty ? text : draft + "\n\n" + text
        }
    }

    enum DrainAction: Equatable {
        case none
        /// The run finished normally: send them as the next message.
        case send(String)
        /// The run did not finish normally (stopped, failed): put them back in the field so nothing is lost
        /// and nothing is sent that the user may no longer want.
        case restore(String)
    }

    static func drainAction(queued: [String], ending: RunEnding?) -> DrainAction {
        guard !queued.isEmpty else {
            return .none
        }
        let text = queued.joined(separator: "\n\n")
        return ending == .completed ? .send(text) : .restore(text)
    }

    /// "N files changed" for a run that changed any, after its closing notice.
    private func appendChangeSummary(for run: RunID?, session: AgentSession) async {
        guard let run else {
            return
        }
        let changes = await Self.completedChanges(session.checkpoints, run: run)
        guard !changes.isEmpty else {
            return
        }
        var entry = IDEAgentEntry(kind: .changes, text: "")
        entry.run = run
        entry.fileChanges = changes
        append(entry)
    }

    private static func completedChanges(_ log: CheckpointLog?, run: RunID?) async -> [IDEAgentFileChange] {
        guard let log, let run else {
            return []
        }
        return await log.changes(in: run).compactMap { change in
            guard change.lastWrittenHash != nil || change.isDeletion else {
                return nil
            }
            return IDEAgentFileChange(path: change.path, original: change.original, observedHash: change.lastWrittenHash,
                                      isDeletion: change.isDeletion)
        }
    }

    private func publishLiveChanges(_ changes: [IDEAgentFileChange]) {
        if liveChanges != changes { liveChanges = changes }
    }

    // MARK: - Approvals

    /// Answers the question on a command's card. The run is paused until this is called, or Stop.
    func decide(callID: String, _ decision: ApprovalDecision) {
        guard session != nil || acpSession != nil else {
            return
        }
        let outcome = Self.outcome(of: decision)
        if let index = entries.lastIndex(where: { $0.approval?.callID == callID }) ?? toolIndex(callID) {
            entries[index].approval = nil
            entries[index].approvalOutcome = outcome
        }
        subagents.updateAll { if !$0.isExternal { $0.resolve(callID: callID, approval: outcome) } }
        refreshAwaiting()
        if let session { Task { await session.resolveApproval(callID: callID, decision: decision) } }
        if let acpSession { Task { await acpSession.resolveApproval(callID: callID, decision: decision) } }
    }

    /// Answers an `ask_user` card; `nil` skips it, and the model is told to use its judgment.
    func answer(callID: String, text: String?) {
        guard session != nil || acpSession != nil else {
            return
        }
        if let index = toolIndex(callID) ?? entries.lastIndex(where: { $0.question?.callID == callID }) {
            entries[index].question = nil
            entries[index].questionOutcome = text == nil ? "Skipped" : "Answered"
        }
        subagents.updateAll { (subagent: inout IDEAgentSubagent) in
            if !subagent.isExternal {
                subagent.resolve(callID: callID, question: text == nil ? "Skipped" : "Answered")
            }
        }
        refreshAwaiting()
        if let session { Task { await session.answerQuestion(callID: callID, answer: text) } }
        if let acpSession { Task { await acpSession.answerQuestion(callID: callID, answer: text) } }
    }

    /// Answers an external agent's `elicitation/create` card; `nil` declines it.
    func answerElicitation(callID: String, text: String?) {
        if let index = toolIndex(callID) {
            entries[index].elicitation = nil
            entries[index].elicitationOutcome = text == nil ? "Declined" : "Answered"
        }
        refreshAwaiting()
        if let continuation = pendingElicitations.removeValue(forKey: callID) {
            continuation.resume(returning: text)
        }
    }

    /// Serves `ACPClientSession`'s `askText`: shows the elicitation as a card and waits.
    /// Plan mode declines without a card, mirroring permission auto-reject.
    private func askElicitation(_ prompt: ACPElicitationPrompt) async -> String? {
        guard mode != .plan else {
            return nil
        }
        let callID = prompt.toolCallId ?? UUID().uuidString
        if let index = toolIndex(callID) {
            entries[index].elicitation = prompt
        } else {
            append(.init(kind: .toolCall(name: prompt.title), text: "", callID: callID, elicitation: prompt))
        }
        isAwaitingUser = true
        onAttention?(.needsYou(prompt.message.isEmpty ? prompt.title : prompt.message))
        return await withCheckedContinuation { continuation in
            pendingElicitations[callID] = continuation
            if stopRequested { answerElicitation(callID: callID, text: nil) }
        }
    }

    private func cancelElicitations() {
        let pending = pendingElicitations
        pendingElicitations = [:]
        for (callID, continuation) in pending {
            if let index = toolIndex(callID) { entries[index].elicitation = nil }
            continuation.resume(returning: nil)
        }
        refreshAwaiting()
    }

    // MARK: - Reverting

    /// Answers a plan card. Approving also switches this chat to that mode. A card showing a
    /// subagent's plan resolves with the child's call id, which the session routes to it.
    func approvePlan(callID: String, mode: PermissionMode) {
        guard session != nil || acpSession != nil else {
            return
        }
        let routed = subagentPlanCalls.removeValue(forKey: callID) ?? callID
        if let index = toolIndex(callID) {
            entries[index].plan = nil
            entries[index].planOutcome = "Approved · \(mode.displayName)"
        }
        refreshAwaiting()
        if let session {
            if mode != .plan { self.mode = mode }
            Task { await session.resolvePlan(callID: routed, decision: .approve(mode)) }
        } else if let acpSession {
            // An external agent's plan (Cursor's `cursor/create_plan`): the mode change goes through
            // `setMode`, so the agent's own mode follows it.
            if mode != .plan { setMode(mode) }
            Task { await acpSession.resolvePlan(callID: callID, decision: .approve(mode)) }
        }
    }

    /// "Keep planning": the model revises with the user's words.
    func revisePlan(callID: String, feedback: String) {
        if session == nil, let acpSession {
            if let index = toolIndex(callID) {
                entries[index].plan = nil
                entries[index].planOutcome = "Changes requested"
            }
            refreshAwaiting()
            Task { await acpSession.resolvePlan(callID: callID, decision: .revise(feedback)) }
            return
        }
        guard let session else {
            return
        }
        let routed = subagentPlanCalls.removeValue(forKey: callID) ?? callID
        if let index = toolIndex(callID) {
            entries[index].plan = nil
            entries[index].planOutcome = "Changes requested"
        }
        refreshAwaiting()
        Task { await session.resolvePlan(callID: routed, decision: .revise(feedback)) }
    }

    /// Whether the run behind a "files changed" card was checked: its own entries, from the prompt that started it
    /// up to the card (`IDEAgentRunVerification`).
    func verification(forChangesCard id: UUID) -> IDEAgentRunVerification {
        guard let card = entries.firstIndex(where: { $0.id == id }) else {
            return .notRun
        }
        let start = entries[..<card].lastIndex { $0.kind == .user } ?? 0
        return IDEAgentRunVerification.make(entries: Array(entries[start..<card]))
    }

    func fileLocation(for path: String) -> (root: URL, path: String)? {
        guard let root = effectiveRoot else { return nil }
        if let repositoryScope { return try? repositoryScope.file(path, primary: root) }
        return (root, path)
    }

    func showDiff(for change: IDEAgentFileChange) {
        guard let file = fileLocation(for: change.path) else { return }
        host?.agentShowDiff(relativePath: file.path, original: change.original, root: file.root)
    }

    /// Puts a finished run's files back. A file the user changed after the agent wrote it is left
    /// alone and listed on the card, where Show Diff compares it with the original.
    func revert(entryID: UUID) {
        guard !isRunning, let host, let root = effectiveRoot,
              let entry = entries.first(where: { $0.id == entryID }), let run = entry.run, !entry.isReverted, !entry.isReviewOnly
        else { return }
        Task { [weak self] in
            guard let self else {
                return
            }
            do {
                let report: RevertReport
                self.writeFlag.isReverting = true
                defer { self.writeFlag.isReverting = false }
                if let session = self.session, self.repositoryScope == nil {
                    report = try await session.revertRun(run)
                } else {
                    // After a relaunch there is no session yet, and reverting must not need one (it would
                    // need a working provider setup): the log and the workspace are enough.
                    let log = await self.ensureCheckpointLog()
                    let workspace = self.workspaceForRevert(root: root, host: host)
                    report = await log.revert(run, using: workspace)
                }
                self.finishRevert(entryID: entryID, report: report)
            } catch {
                self.append(.init(kind: .error, text: error.localizedDescription))
            }
        }
    }

    /// Reverts the runs behind several "files changed" cards at once (the Changes tab's Revert All), newest
    /// first so a file several runs changed ends as it was before the oldest. Cards already reverted are
    /// skipped; files edited afterwards are left alone and named, as with a single card.
    func revertRuns(entryIDs: [UUID]) {
        guard !isRunning, let host, let root = effectiveRoot else {
            return
        }
        let wanted = Set(entryIDs)
        let cards = entries.filter { wanted.contains($0.id) && $0.kind == .changes && !$0.isReverted && !$0.isReviewOnly && $0.run != nil }
        let runs = cards.compactMap(\.run)
        guard !runs.isEmpty else {
            return
        }
        Task { [weak self] in
            guard let self else {
                return
            }
            do {
                let report: RevertReport
                self.writeFlag.isReverting = true
                defer { self.writeFlag.isReverting = false }
                if let session = self.session, self.repositoryScope == nil {
                    report = try await session.revertRuns(runs)
                } else {
                    let log = await self.ensureCheckpointLog()
                    let workspace = self.workspaceForRevert(root: root, host: host)
                    report = await log.revertRuns(runs, using: workspace)
                }
                for card in cards {
                    guard let index = self.entries.firstIndex(where: { $0.id == card.id }) else { continue }
                    let paths = Set(card.fileChanges.map(\.path))
                    let conflicts = report.conflicts.filter { paths.contains($0.path) }
                    self.entries[index].conflicts = conflicts.map { IDEAgentFileChange(path: $0.path, original: $0.original) }
                    self.entries[index].isReverted = conflicts.isEmpty && report.failures.keys.allSatisfy { !paths.contains($0) }
                }
                self.announce(report)
            } catch {
                self.append(.init(kind: .error, text: error.localizedDescription))
            }
        }
    }

    private func finishRevert(entryID: UUID, report: RevertReport) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return
        }
        entries[index].conflicts = report.conflicts.map { IDEAgentFileChange(path: $0.path, original: $0.original) }
        entries[index].isReverted = report.isComplete
        announce(report)
    }

    /// What a revert did, as notices (and errors for what could not be done).
    private func announce(_ report: RevertReport, prefix: String = "") {
        var parts: [String] = []
        if !report.reverted.isEmpty { parts.append("Reverted \(report.reverted.count) \(report.reverted.count == 1 ? "file" : "files").") }
        if !report.conflicts.isEmpty {
            parts.append("\(report.conflicts.count) changed since the agent wrote \(report.conflicts.count == 1 ? "it" : "them") and \(report.conflicts.count == 1 ? "was" : "were") left as is.")
        }
        if !prefix.isEmpty || !parts.isEmpty { append(.init(kind: .notice, text: ([prefix] + parts).filter { !$0.isEmpty }.joined(separator: " "))) }
        for (path, reason) in report.failures.sorted(by: { $0.key < $1.key }) {
            append(.init(kind: .error, text: "Could not revert \(path): \(reason)"))
        }
    }

    // MARK: - Shortening

    /// `/compact`: summarizes the earlier conversation to free up the window. `focus` says what to keep in detail.
    func compact(focus: String?) async {
        guard supportsAgentKitOnlyFeatures else {
            appendNotice("Shortening is not available for an external ACP agent.")
            return
        }
        guard !isRunning, !isCompacting, let host, let root = effectiveRoot else {
            return
        }
        guard session != nil || !(restoredItems ?? []).isEmpty else {
            appendNotice("There is nothing to shorten yet.")
            return
        }
        isCompacting = true
        status = "Summarizing the conversation…"
        defer {
            isCompacting = false
            status = nil
        }
        do {
            let active = try await currentSession(root: root, host: host)
            let report = try await active.compactNow(focus: focus)
            if report.changedAnything {
                // Read first: the notice and the save must land together, with no suspension between.
                let items = await active.items
                let checkpoints = await active.checkpoints.snapshot()
                handle(.compacted(report))
                persist(items: items, checkpoints: checkpoints)
            } else if report.summaryFailed {
                appendError("The summary could not be written, so the conversation was not shortened.")
            } else {
                appendNotice("The conversation is already short; there is nothing to summarize yet.")
            }
        } catch {
            appendError(error.localizedDescription)
        }
    }

    // MARK: - Rewinding and forking

    /// The messages this chat can go back to, newest first. Empty for ACP conversations:
    /// rewind is an AgentKit-session feature an external agent cannot honour.
    var rewindTargets: [IDEAgentRewindTarget] {
        IDEAgentRewind.targets(in: isACPConversation ? IDEAgentRewind.withTranscriptPositions(entries) : entries)
    }

    /// Whether the hover controls on a message can go back to it.
    func canRewind(to entry: IDEAgentEntry) -> Bool {
        guard !isRunning, entry.kind == .user else {
            return false
        }
        return isACPConversation || entry.itemIndex != nil
    }

    /// An external agent's chat saved as history: its user and assistant messages, in order.
    static func acpItems(_ entries: some Sequence<IDEAgentEntry>) -> [ConversationItem] {
        entries.compactMap { entry in
            switch entry.kind {
            case .user:
                .user(entry.text)
            case .assistant:
                .assistant(entry.text)
            default:
                nil
            }
        }
    }

    /// Goes back to before the user message `entryID`: its conversation, the files the agent changed since,
    /// or both. The message goes back into the field to be sent again, or changed. Not while a run is going.
    @discardableResult
    func rewind(to entryID: UUID, scope: IDEAgentRewind.Scope) async -> Bool {
        guard !isRunning, let host, let root = effectiveRoot,
              let position = entries.firstIndex(where: { $0.id == entryID }), entries[position].kind == .user,
              let target = rewindTargets.first(where: { $0.id == entryID })
        else { return false }

        var report: RevertReport?
        if scope != .conversation, !target.runs.isEmpty {
            writeFlag.isReverting = true
            defer { writeFlag.isReverting = false }
            if let session, repositoryScope == nil {
                do { report = try await session.revertRuns(target.runs) } catch {
                    append(.init(kind: .error, text: error.localizedDescription))
                    return false
                }
            } else {
                // After a relaunch there is no session, and going back must not need one.
                let log = await ensureCheckpointLog()
                report = await log.revertRuns(target.runs, using: workspaceForRevert(root: root, host: host))
            }
        }

        guard scope != .code else {
            if let report { markReverted(report, inEntriesAfter: position) }
            announce(report ?? RevertReport(), prefix: report == nil ? "No file changes to revert from this message on." : "")
            return true
        }

        if isACPConversation {
            return await rewindACPConversation(at: position, report: report)
        }
        let itemIndex = target.itemIndex
        if let session {
            do { try await session.rewind(toBeforeItem: itemIndex) } catch {
                append(.init(kind: .error, text: error.localizedDescription))
                return false
            }
            todos = await session.todoList.items
        } else {
            restoredItems = Array((restoredItems ?? []).prefix(itemIndex))
            todos = TodoList.latest(in: restoredItems ?? [])
            restoredTodos = []
        }
        let text = entries[position].text
        entries.removeSubrange(position...)
        draft = text
        status = nil
        if let report {
            announce(report, prefix: "Went back to before that message.")
        } else {
            append(.init(kind: .notice, text: "Went back to before that message."))
        }
        let items = await session?.items ?? restoredItems ?? []
        persist(items: items, checkpoints: await checkpointLog?.snapshot() ?? restoredRuns)
        return true
    }

    /// The conversation half of a rewind in an external agent's chat. The agent keeps its own history and ACP
    /// cannot cut it, so its session is closed rather than left holding what was removed; the next message starts
    /// a new one and carries the conversation up to here (`acpOwesHandoff`, `docs/harness/agent-harness-10.md`).
    private func rewindACPConversation(at position: Int, report: RevertReport?) async -> Bool {
        let text = entries[position].text
        entries.removeSubrange(position...)
        pruneSubagents()
        draft = text
        status = nil
        releaseACPProcess()
        lastACPSessionID = nil
        acpLaunchFingerprint = nil
        // This notice says what the session notice would.
        acpExplainedFreshSession = true
        let agent = acpAgentName ?? acpDefinition?.displayName ?? "The agent"
        let carried = IDEACPHandoff.turns(from: entries).isEmpty
            ? "Your next message starts a new session."
            : "Your next message starts a new session and brings the conversation up to here."
        let prefix = "Went back to before that message. \(agent)'s session was closed, since it would still remember what was removed. \(carried)"
        if let report {
            announce(report, prefix: prefix)
        } else {
            append(.init(kind: .notice, text: prefix))
        }
        persist(items: Self.acpItems(entries), checkpoints: await checkpointLog?.snapshot() ?? restoredRuns)
        return true
    }

    /// The cards of the runs a revert reached show what happened to their files.
    private func markReverted(_ report: RevertReport, inEntriesAfter position: Int) {
        for index in entries.indices where index > position && entries[index].kind == .changes {
            let paths = Set(entries[index].fileChanges.map(\.path))
            let conflicts = report.conflicts.filter { paths.contains($0.path) }
            entries[index].conflicts = conflicts.map { IDEAgentFileChange(path: $0.path, original: $0.original) }
            entries[index].isReverted = conflicts.isEmpty && report.failures.keys.allSatisfy { !paths.contains($0) }
        }
    }

    /// What a fork starts from: this chat's transcript and history up to before `entryID` (all of it if
    /// `nil`). "Files changed" cards are left out: their originals belong to this chat. `nil` while a run is going.
    func forkState(before entryID: UUID?) async -> (entries: [IDEAgentEntry], items: [ConversationItem], title: String)? {
        guard !isRunning else {
            return nil
        }
        if isACPConversation {
            // The agent's own history cannot be copied; the fork's first message hands its transcript to a
            // new session instead (`acpOwesHandoff`).
            var keptEntries = entries
            if let entryID {
                guard let position = entries.firstIndex(where: { $0.id == entryID }), entries[position].kind == .user
                else { return nil }
                keptEntries = Array(entries[..<position])
            }
            keptEntries = Self.withoutSubagents(keptEntries)
            return (keptEntries, Self.acpItems(keptEntries), title)
        }
        let allItems = await session?.items ?? restoredItems ?? []
        var keptEntries = entries
        var keptItems = allItems
        if let entryID {
            guard let position = entries.firstIndex(where: { $0.id == entryID }), entries[position].kind == .user,
                  let itemIndex = entries[position].itemIndex, itemIndex <= allItems.count
            else { return nil }
            keptEntries = Array(entries[..<position])
            keptItems = Array(allItems.prefix(itemIndex))
        }
        keptEntries = Self.withoutSubagents(keptEntries)
        return (keptEntries, keptItems, title)
    }

    /// Makes this (new, empty) chat a fork of another.
    func adoptFork(entries newEntries: [IDEAgentEntry], items: [ConversationItem], title: String, archive: [HandoffTurn] = [],
                   repositories: [IDEAgentRepository] = []) {
        guard isEmpty, !isRunning else {
            return
        }
        // Keep historical names reserved without transferring grants to another thread.
        if !repositories.isEmpty {
            bindProvider(.native)
            installRepositories(repositories.map { item in
                var removed = item
                removed.access = .revoked
                removed.bookmark = nil
                return removed
            })
        }
        entries = newEntries
        // The forked history may hold a handoff whose notes point at `read_conversation`.
        conversationArchive = Self.holdsConversation(items) ? archive : []
        restoredItems = items
        todos = TodoList.latest(in: items)
        restoredTodos = todos
        customTitle = title + " (fork)"
        persist(items: items, checkpoints: [])
    }

    /// Books tokens produced by `model`: the totals, the per-model split, and the hosted-only
    /// cost. The main model keeps its old pricing (nil for a local chat); helper-model turns are
    /// priced at 0, so local tokens never clear the hosted estimate. Anything else prices
    /// against the table under its own model id.
    private func bookUsage(_ turnUsage: TokenUsage, model: String) {
        if turnUsage.inputTokens > 0 { contextTokens = turnUsage.inputTokens }
        usage = usage + turnUsage
        usageByModel[model, default: TokenUsage()] = usageByModel[model, default: TokenUsage()] + turnUsage
        let turnCost: Double?
        if model == effectiveChoice.model {
            turnCost = settings.cost(of: turnUsage, for: effectiveChoice)
        } else if let helper = settings.helperChoice, model == helper.model {
            turnCost = 0
        } else {
            turnCost = IDEAgentPrices(text: settings.priceTableText).cost(of: turnUsage, model: model)
        }
        if let turnCost, let total = cost { cost = total + turnCost } else { cost = nil }
    }

    /// What the provider last said is left of its rate limit; explains a wait in the status line.
    @ObservationIgnored private var rateLimit: RateLimitStatus?

    /// When a run of this chat last ended, for the tab's tooltip.
    private(set) var lastActivity: Date?
    private(set) var activityOutcome = "Finished"
    var activityProvider: String {
        acpAgentName ?? acpDefinition?.displayName ?? (effectiveChoice.model.isEmpty ? "Umbra Native" : effectiveChoice.model)
    }

    /// A failed request waiting to be sent again: drawn as a banner over the composer instead of the status line.
    private(set) var retryState: IDEAgentRetryState?

    /// Sends the request that is waiting to be retried now instead of when its wait ends. Does nothing
    /// when no retry is waiting.
    func retryNow() {
        guard retryState != nil, let session, session.retryNow() else {
            return
        }
        retryState?.nextAttemptAt = Date()
    }

    /// What the strip above the message box shows (`IDEAgentRunPresentation`). While a run is going the transcript
    /// is not read: it changes on every streamed flush, and the message box must not redraw for each one.
    func runPresentation(isPendingCardVisible: Bool) -> IDEAgentRunPresentation {
        var inputs = IDEAgentRunPresentation.Inputs(
            pendingDecision: pendingDecision, isPendingCardVisible: isPendingCardVisible, retry: retryState,
            isRunning: isRunning, status: status, lingeringCount: lingeringSubagents.count,
            isStoppingSubagents: isStoppingSubagents, queueCount: queue.count)
        if !isRunning {
            inputs.finalEntry = entries.last
            inputs.endedByStop = activityOutcome == "Stopped"
            if let last = entries.lastIndex(where: { $0.kind == .user }) {
                inputs.changedFilesInLastTurn = entries[last...].last { $0.kind == .changes }?.fileChanges.count ?? 0
            }
        }
        return IDEAgentRunPresentation.make(inputs)
    }

    /// The entry the user has to act on (an approval, a question, a plan), the first one when several wait.
    var pendingDecision: IDEAgentEntry? {
        guard isAwaitingUser else {
            return nil
        }
        return entries.first { $0.isWaitingForUser || isWaitingOnSubagent($0) }
    }

    /// Whether a helper agent shown on this row, or one below it, has a card open.
    func isWaitingOnSubagent(_ entry: IDEAgentEntry) -> Bool {
        entry.subagentIDs.contains { id in subagents.subtree(of: id).contains { !$0.waiting.isEmpty } }
    }

    /// The summary of the model's reasoning for the turn in progress, as it streams.
    @ObservationIgnored private var reasoningSummary = ""

    /// "Thinking: <the latest line of the summary>", cut to fit the status line; plain "Thinking…" before
    /// any summary text has arrived.
    static func thinkingStatus(_ summary: String, limit: Int = 90) -> String {
        let line = summary.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty } ?? ""
        guard !line.isEmpty else {
            return "Thinking…"
        }
        return line.count <= limit ? "Thinking: \(line)" : "Thinking: \(line.prefix(limit - 1))…"
    }

    func handle(_ event: AgentEvent) {
        if retryState != nil, !IDEAgentRetryState.keeps(event) {
            // The resent request is answering (or the run ended): the wait is over.
            retryState = nil
            switch event {
            case .textDelta, .reasoningDelta, .toolCallOutput:
                status = "Thinking…"
            default:
                break // sets its own status below
            }
        }
        if case .textDelta(let delta) = event {
            if !reasoningSummary.isEmpty {
                // The answer has started; the summary of the thinking before it is no longer news.
                reasoningSummary = ""
                status = "Thinking…"
            }
            pendingText += delta
            scheduleFlush()
            return
        }
        if case .reasoningDelta(let delta) = event {
            // Providers that stream a summary of their reasoning (Claude, OpenAI, Muse) show its latest
            // line in the status; nothing is added to the transcript.
            reasoningSummary += delta
            status = Self.thinkingStatus(reasoningSummary)
            return
        }
        if case let .toolCallOutput(id, chunk) = event {
            pendingOutput[id, default: ""] += chunk
            scheduleFlush()
            return
        }
        if case let .subagent(outer, inner) = event, Self.isStreamedPiece(inner), let id = subagentID(for: outer) {
            pendingChildEvents.append((id, inner))
            scheduleFlush()
            return
        }
        flush()

        switch event {
        case .runStarted(let id):
            currentRun = id
        case .stateChanged(let state):
            switch state {
            case .idle:
                status = nil
            case .streaming:
                turnStart = entries.count
                reasoningSummary = ""
                status = "Thinking…"
            case .runningTools(let names):
                // What the calls do, from their arguments, instead of their tool names.
                let calls = entries[min(turnStart, entries.count)...].compactMap { entry -> IDEAgentActivityText.Call? in
                    guard case .toolCall(let name) = entry.kind, entry.output == nil else {
                        return nil
                    }
                    return IDEAgentActivityText.Call(name: name, arguments: entry.text)
                }
                status = IDEAgentActivityText.current(calls: calls) ?? "Running \(names.joined(separator: ", "))…"
            case .awaitingApproval:
                status = "Waiting for your approval…"
            case .awaitingAnswer:
                status = "Waiting for your answer…"
            case .awaitingPlanApproval:
                status = "Waiting for you to approve the plan…"
            }
        case .textDelta, .reasoningDelta:
            break // handled above, before the flush
        case .turnRestarted:
            entries.removeSubrange(min(turnStart, entries.count)...)
            status = "Retrying…"
        case .rateLimit(let latest):
            rateLimit = latest
        case let .retryScheduled(attempt, delay):
            status = IDEAgentToolSummary.retryStatus(attempt: attempt, delay: delay, rateLimit: rateLimit)
            retryState = IDEAgentRetryState(
                attempt: attempt, nextAttemptAt: Date().addingTimeInterval(delay), exhaustedLimit: rateLimit?.exhausted)
        case .assistantMessage(let text):
            // The turn's finished text. Its streamed copy is already in the transcript, ahead of
            // any tool cards the same turn produced (a tool call closes the streaming entry), so
            // finalize that one instead of adding a second.
            let streamed = entries.indices.last { $0 >= min(turnStart, entries.count) && entries[$0].kind == .assistant }
            if let index = streamed {
                entries[index].text = text
                entries[index].isStreaming = false
            } else {
                append(.init(kind: .assistant, text: text))
            }
        case let .toolCallStarted(id, name):
            closeStreamingEntry()
            var entry = IDEAgentEntry(kind: .toolCall(name: name), text: "", callID: id)
            entry.toolStartedAt = Date()
            append(entry)
            // A child can be reported before the call that links to it arrives.
            for child in subagents.all where child.isExternal && child.callID == id && child.parentID == nil {
                placeSubagent(child.id)
            }
        case let .toolCallArguments(id, name, arguments):
            if let index = toolIndex(id) {
                entries[index].text = arguments
                if name == "run_command" { entries[index].kind = .toolCall(name: name) }
                if IDEAgentTranscriptRows.isCommandTool(name) {
                    let input = try? JSONValue(parsing: arguments)
                    let reported = input?["cwd"]?.stringValue ?? input?["workdir"]?.stringValue
                    entries[index].workingDirectory = reported?.isEmpty == false ? reported : nil
                    if entries[index].workingDirectory == nil, !isACPConversation {
                        entries[index].workingDirectory = effectiveRoot?.path
                    }
                }
            }
        case let .toolCallFinished(id, _, output):
            if let index = toolIndex(id) {
                entries[index].output = output
                entries[index].toolFinishedAt = Date()
                // Finished without an answer (Stop, or a permission timeout): the question is moot.
                entries[index].approval = nil
                entries[index].question = nil
                entries[index].plan = nil
                entries[index].elicitation = nil
            }
            refreshAwaiting()
        case .toolCallOutput:
            break
        case let .toolCallOutputSnapshot(id, text):
            if let index = toolIndex(id), entries[index].output == nil {
                entries[index].liveOutput = text
                entries[index].liveOutputIsSnapshot = true
            }
        case .approvalRequested(let request):
            if let index = toolIndex(request.callID) { entries[index].approval = request }
            isAwaitingUser = true
            onAttention?(.needsYou(request.diff != nil ? "Wants to change a file: \(request.command)" : "Wants to run: \(request.command)"))
        case .questionAsked(let question):
            if let index = toolIndex(question.callID) { entries[index].question = question }
            isAwaitingUser = true
            onAttention?(.needsYou(question.question))
        case let .planProposed(callID, plan):
            if let index = toolIndex(callID) { entries[index].plan = plan }
            isAwaitingUser = true
            onAttention?(.needsYou("A plan is ready for your approval."))
        case .todosUpdated(let items):
            todos = items
        case .unreadableToolCall:
            // The loop has told the model and it is trying again; say so rather than leave a silent gap.
            append(.init(kind: .notice, text: "The model wrote a tool call that could not be read. Asking it to try again."))
        case .compacted(let report):
            // A summary replaces the start of the history, so every recorded position is now wrong.
            if report.summarizedItems > 0 { for index in entries.indices { entries[index].itemIndex = nil } }
            if report.estimatedTokensAfter > 0 { contextTokens = report.estimatedTokensAfter }
            if let notice = Self.compactionNotice(report) { append(.init(kind: .notice, text: notice)) }
        case let .continuing(reason, attempt):
            append(.init(kind: .notice, text: IDEAgentToolSummary.continuationNotice(reason, attempt: attempt)))
        case .stepFinished(let items):
            noteStep(items)
        case let .stopGateChecked(passed, summary):
            // A pass is silent; a block shows why the run continues instead of ending.
            if !passed { append(.init(kind: .notice, text: summary)) }
        case let .subagent(parentID, inner):
            if subagents[parentID]?.isExternal == true {
                applyToExternalSubagent(parentID, inner)
                break
            }
            if let id = subagentID(for: parentID) { subagents.update(id) { $0.apply(inner) } }
            // A delegated child's progress lands on its parent `task`/`explore` card, labelled
            // with the agent. Its approvals, questions and plans use the existing cards: the
            // child's call id resolves through the session, which routes it to the waiting child.
            let parentIndex = toolIndex(parentID)
            let agent = parentIndex.map { subagentName(for: entries[$0]) } ?? "Subagent"
            switch inner {
            case .approvalRequested(var request):
                request.title = "[\(agent)] \(request.title)"
                if let index = parentIndex {
                    entries[index].approval = request
                    entries[index].liveOutput = IDEAgentLiveOutput.append(
                        entries[index].liveOutput, "\n\(agent) wants approval: \(request.command)")
                }
                isAwaitingUser = true
                onAttention?(.needsYou("\(agent) wants to run: \(request.command)"))
            case .questionAsked(let question):
                if let index = parentIndex {
                    entries[index].question = question
                    entries[index].liveOutput = IDEAgentLiveOutput.append(
                        entries[index].liveOutput, "\n\(agent) asks: \(question.question)")
                }
                isAwaitingUser = true
                onAttention?(.needsYou("\(agent) asks: \(question.question)"))
            case let .planProposed(childCallID, plan):
                if let index = parentIndex, let callID = entries[index].callID {
                    entries[index].plan = plan
                    subagentPlanCalls[callID] = childCallID
                    entries[index].liveOutput = IDEAgentLiveOutput.append(
                        entries[index].liveOutput, "\n\(agent) proposed a plan.")
                }
                isAwaitingUser = true
                onAttention?(.needsYou("\(agent) proposed a plan."))
            case .toolCallStarted(_, let name):
                if let index = parentIndex {
                    entries[index].liveOutput = IDEAgentLiveOutput.append(
                        entries[index].liveOutput, "\n\(agent): \(name)…")
                }
            case let .toolCallFinished(id, name, output):
                // A finished child call clears a card it raised: it is answered, whatever it was.
                for index in entries.indices where entries[index].approval?.callID == id {
                    entries[index].approval = nil
                }
                for index in entries.indices where entries[index].question?.callID == id {
                    entries[index].question = nil
                }
                if let index = parentIndex, output.isError {
                    entries[index].liveOutput = IDEAgentLiveOutput.append(
                        entries[index].liveOutput, "\n\(agent): \(name) failed.")
                }
            case .assistantMessage(let text):
                if let index = parentIndex, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    entries[index].liveOutput = IDEAgentLiveOutput.append(
                        entries[index].liveOutput, "\n\(agent): \(text.prefix(300))")
                }
            default:
                break
            }
        case .subagentSession(let status):
            noteSubagent(status)
        case let .subagentFinished(_, agent, description, _, ending):
            // A background child's report goes to the model as a note; the user sees that it finished.
            var text = "Subagent “\(description)” (\(agent)) finished in the background."
            if case .failed(let message) = ending { text = "Subagent “\(description)” (\(agent)) failed: \(message)" }
            var notice = IDEAgentEntry(kind: .notice, text: text)
            notice.toolFinishedAt = Date()
            append(notice)
        case .usage(let turnUsage):
            // The input of the latest turn is what the window holds right now. The tokens and
            // price land with the `.usageDetailed` that follows this event.
            if turnUsage.inputTokens > 0 { contextTokens = turnUsage.inputTokens }
        case let .usageDetailed(model, turnUsage):
            // An external agent that names no model is listed under its own name, with no price.
            bookUsage(turnUsage, model: model.isEmpty && isACPConversation ? (acpAgentName ?? "External agent") : model)
        case .runEnded(let ending):
            lastEnding = ending
            switch ending {
            case .completed:
                activityOutcome = "Completed"
            case .stopped:
                activityOutcome = "Stopped"
            case .failed:
                activityOutcome = "Failed"
            default:
                activityOutcome = "Ended early"
            }
            closeStreamingEntry()
            // A native child ends with the run that holds it; an external one can carry on.
            subagents.settle(where: { !$0.isExternal }, to: .cancelled)
            // Nothing can answer a card once its run is over (an agent that never reported the
            // call, a disconnect). Leaving its buttons live would invite a click that does nothing.
            // A plan card keeps its own outcome handling.
            for index in entries.indices where entries[index].approval != nil || entries[index].question != nil
                || entries[index].elicitation != nil {
                if entries[index].approval != nil { entries[index].approvalOutcome = "Not answered" }
                if entries[index].question != nil { entries[index].questionOutcome = "Not answered" }
                if entries[index].elicitation != nil { entries[index].elicitationOutcome = "Not answered" }
                entries[index].approval = nil
                entries[index].question = nil
                entries[index].elicitation = nil
            }
            isAwaitingUser = entries.contains { $0.plan != nil } || subagents.hasWaiting
            // T3's "terminal settlement": a call the agent started and never finished is settled too.
            IDEAgentEntry.settlingUnfinishedCalls(&entries)
            if case .failed(let message) = ending, IDEAgentNetworkFailure.offersRetry(message) {
                // The turn never landed in the history. Drop its partial text so Retry starts clean.
                dropUncommittedTurn()
                var entry = IDEAgentEntry(kind: .error, text: message)
                entry.canRetry = true
                append(entry)
            } else if let message = IDEAgentToolSummary.endingMessage(ending, iterationLimit: iterationLimit) {
                append(.init(kind: message.isError ? .error : .notice, text: message.text))
            }
        }
    }

    /// Removes the model turn that failed before it was saved. A user message is never part of it.
    private func dropUncommittedTurn() {
        guard entries.indices.contains(turnStart) else {
            return
        }
        guard !entries[turnStart...].contains(where: { $0.kind == .user }) else {
            return
        }
        entries.removeSubrange(turnStart...)
    }

    /// What the transcript says when the agent shortened its own context. Nothing for a pass that changed nothing.
    static func compactionNotice(_ report: CompactionReport) -> String? {
        guard report.changedAnything else {
            return nil
        }
        var parts: [String] = []
        if report.stubbedOutputs > 0 {
            parts.append("cleared \(report.stubbedOutputs) old tool \(report.stubbedOutputs == 1 ? "output" : "outputs")")
        }
        if report.summarizedItems > 0 { parts.append("summarized \(report.summarizedItems) earlier messages") }
        var text = "Context was getting full: " + parts.joined(separator: " and ") + "."
        if report.summaryFailed { text += " The summary could not be written, so only old outputs were cleared." }
        return text
    }

    func appendNotice(_ text: String) { append(.init(kind: .notice, text: text)) }

    func appendError(_ text: String) { append(.init(kind: .error, text: text)) }

    private var streamingIndex: Int? {
        entries.lastIndex { $0.kind == .assistant && $0.isStreaming }
    }

    private func toolIndex(_ id: String) -> Int? {
        entries.lastIndex { $0.callID == id }
    }

    /// The agent behind a `task` card's arguments, for labelling a child's progress and approvals.
    private func subagentName(for entry: IDEAgentEntry) -> String {
        if case .toolCall(let name) = entry.kind, name == "explore" {
            return "explore"
        }
        guard let object = (try? JSONValue(parsing: entry.text))?.objectValue,
              let agent = object["agent"]?.stringValue, !agent.isEmpty
        else { return "Subagent" }
        return agent
    }

    /// Stops one running subagent by its session id and leaves the rest of the run going.
    func stopSubagent(sessionID: String) {
        guard let session else {
            return
        }
        Task { await session.stopChild(id: sessionID) }
    }

    func stopCommand(entryID: UUID) {
        guard let callID = entries.first(where: { $0.id == entryID })?.callID else {
            return
        }
        if let job = jobs.running.last(where: { $0.callID == callID }) {
            jobs.stop(job.id)
        } else if callID.hasPrefix("shell-") {
            shellTask?.cancel()
        } else if let acpSession, stoppableTerminalCalls.contains(callID) {
            Task { await acpSession.stopTerminals(for: callID) }
        }
    }

    var commandItems: [IDEAgentCommandItem] {
        IDEAgentCommandLog.items(
            entries, jobs: jobs.all, isExternalAgent: reportsForeignCommands) { [subagents] in subagents[$0]?.title }
    }

    /// Whether an external agent runs commands of its own here, which Umbra only hears about.
    var reportsForeignCommands: Bool { isACPConversation }

    /// Run Again: the user's own run of a finished job, as it ran (folder, added variables, sandbox), in
    /// the background, so it can stay running while you work.
    func rerunJob(_ id: UUID) {
        guard let job = jobs[id], !job.isRunning, job.cannotRerun == nil, host != nil else {
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: job.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            appendNotice("Cannot run that command again: \(job.directory) is gone.")
            return
        }
        startBackgroundJob(
            job.command, directory: job.directory, environment: job.environment,
            sandboxProfile: job.sandboxProfile, prompt: job.prompt)
    }

    /// A command of the user's own that does not take the chat's turn and has no time limit.
    private func startBackgroundJob(
        _ command: String, directory: String, environment extra: [String: String] = [:],
        sandboxProfile: String? = nil, prompt: String
    ) {
        guard repositoryScope == nil else { return }
        guard let host else {
            return
        }
        let jobs = self.jobs
        let generation = jobs.generation
        var job = IDEAgentJob(origin: .you, command: command, directory: directory)
        job.prompt = prompt
        job.environment = extra
        let started = job
        Task {
            var environment = await host.agentCommandEnvironment()
            environment.merge(extra) { $1 }
            // The chat was closed or emptied while the environment was read.
            guard jobs.generation == generation else {
                return
            }
            _ = try? await jobs.run(
                AgentCommandSpec(
                    command: command, workingDirectory: URL(fileURLWithPath: directory, isDirectory: true),
                    environment: environment, timeout: .infinity, sandboxProfile: sandboxProfile),
                as: started)
        }
    }

    /// Shell commands and startup errors belong to the UI. Keep the last complete model turn intact.
    private func saveHostActivity() {
        guard let store, let root = host?.agentProjectRoot else {
            return
        }
        let snapshot = store.load(conversationID, projectRoot: root.path)
        persist(items: snapshot?.items ?? restoredItems ?? [], checkpoints: lastSavedCheckpoints,
                children: snapshot?.children)
    }

    private func saveJobChange() {
        guard isRunning, shellTask == nil else {
            saveHostActivity()
            return
        }
        guard let store, let root = host?.agentProjectRoot else {
            return
        }
        // Jobs may start between safe model checkpoints. Update only the job list
        // so unfinished tool calls never enter the resumable model history.
        guard var snapshot = store.load(conversationID, projectRoot: root.path), let data = snapshot.host,
              var saved = try? JSONDecoder().decode(IDEAgentSavedTranscript.self, from: data) else { return }
        saved.jobs = jobs.saved
        guard let updated = try? JSONEncoder().encode(saved) else {
            return
        }
        snapshot.host = updated
        try? store.save(snapshot)
    }

    private func resave() {
        guard !isRunning else {
            return
        }
        if acpSession != nil {
            saveAfterSubagent()
        } else if let session {
            Task { [weak self] in
                let items = await session.items
                let checkpoints = await session.checkpoints.snapshot()
                guard let self, !self.isRunning, self.session === session else {
                    return
                }
                self.persist(items: items, checkpoints: checkpoints)
            }
        } else {
            persist(items: restoredItems ?? [], checkpoints: restoredRuns)
        }
    }

    func canStopCommand(entryID: UUID) -> Bool {
        guard let entry = entries.first(where: { $0.id == entryID }), entry.output == nil, let callID = entry.callID else {
            return false
        }
        return callID.hasPrefix("shell-") || stoppableTerminalCalls.contains(callID)
            || jobs.running.contains { $0.callID == callID }
    }

    /// Stops the running child started by one `task`/`explore` call, if any.
    func stopSubagentsForCall(_ parentCallID: String) {
        guard let session else {
            return
        }
        Task {
            let running = await session.runningChildCalls
            if let id = running[parentCallID] { await session.stopChild(id: id) }
        }
    }

    // MARK: - Helper agents

    private static func isStreamedPiece(_ event: AgentEvent) -> Bool {
        switch event {
        case .textDelta, .toolCallOutput:
            true
        default:
            false
        }
    }

    private static func outcome(of decision: ApprovalDecision) -> String {
        switch decision {
        case .approve:
            "Approved"
        case .approveEditing:
            "Edited and approved"
        case .deny:
            "Denied"
        }
    }

    private func refreshAwaiting() {
        // Written only on a change: a child reports often, and every write redraws whatever reads it.
        let waiting = entries.contains(where: \.isWaitingForUser) || subagents.hasWaiting
        if isAwaitingUser != waiting { isAwaitingUser = waiting }
    }

    /// Answers a card; `child` is the helper agent whose card it is, nil for the chat's own.
    func decide(callID: String, child: String?, _ decision: ApprovalDecision) {
        // A native child's card is answered through the chat's session, which routes it.
        guard let child, subagents[child]?.isExternal == true else {
            return decide(callID: callID, decision)
        }
        guard let acpSession else {
            return
        }
        subagents.update(child) { $0.resolve(callID: callID, approval: Self.outcome(of: decision)) }
        refreshAwaiting()
        Task { await acpSession.resolveApproval(callID: callID, childSessionID: child, decision: decision) }
    }

    func answer(callID: String, child: String?, text: String?) {
        guard let child, subagents[child]?.isExternal == true else {
            return answer(callID: callID, text: text)
        }
        subagents.update(child) { $0.resolve(callID: callID, question: text == nil ? "Skipped" : "Answered") }
        refreshAwaiting()
    }

    /// The record an event wrapped with `outer` belongs to: an external child's session id, or for a
    /// native child, the record on the `task`/`explore` card `outer` names (made on its first event).
    private func subagentID(for outer: String) -> String? {
        if subagents[outer]?.isExternal == true {
            return outer
        }
        guard let index = toolIndex(outer), case .toolCall(let name) = entries[index].kind,
              name == "task" || name == "explore" else { return nil }
        if let id = entries[index].subagentIDs.first(where: { subagents[$0]?.isExternal == false }) {
            return id
        }
        let arguments = (try? JSONValue(parsing: entries[index].text))?.objectValue
        let task = ["prompt", "task", "question"].lazy.compactMap { arguments?[$0]?.stringValue }.first ?? ""
        let named = arguments?["description"]?.stringValue ?? ""
        let child = IDEAgentSubagent(
            id: "task-\(entries[index].id.uuidString)", parentID: nil,
            title: named.isEmpty ? IDEAgentSubagent.line(task.isEmpty ? name : task) : named,
            agent: subagentName(for: entries[index]), task: task, state: .running, startedAt: Date(),
            callID: outer, isExternal: false)
        guard subagents.put(child) else {
            return nil
        }
        entries[index].subagentIDs.append(child.id)
        return child.id
    }

    /// A `session:` call continues an earlier child, so its arguments need not name it; the session does.
    private func describeNativeSubagents(_ infos: [AgentSession.ChildInfo], calls: [String: String]) {
        for child in subagents.all where !child.isExternal && child.isLive {
            guard let call = child.callID, let session = calls[call],
                  let info = infos.first(where: { $0.id == session }) else { continue }
            var named = child
            named.agent = info.agent
            if !info.description.isEmpty { named.title = info.description }
            if named != child { subagents.put(named) }
        }
    }

    private func noteSubagent(_ status: SubagentSessionStatus) {
        let was = subagents[status.id]
        subagents.note(status, root: effectiveRoot)
        guard subagents[status.id] != nil else {
            return
        }
        subagents.update(status.id) { $0.callID = status.linkedCallID ?? $0.callID }
        placeSubagent(status.id)
        refreshAwaiting()
        if was?.isLive == true, subagents[status.id]?.isLive == false { saveAfterSubagent() }
    }

    /// Gives an external child one row in its parent's transcript: the call that links to it, else a
    /// row of its own.
    private func placeSubagent(_ id: String) {
        guard let child = subagents[id] else {
            return
        }
        if let parent = child.parentID {
            subagents.update(parent) { Self.place(child, in: &$0.entries, owner: parent) }
        } else {
            let adds = !entries.contains { $0.subagentIDs.contains(id) }
                && !entries.contains { $0.callID != nil && $0.callID == child.callID }
            if adds { closeStreamingEntry() }
            Self.place(child, in: &entries, owner: nil)
        }
    }

    private static func place(_ child: IDEAgentSubagent, in rows: inout [IDEAgentEntry], owner: String?) {
        if let call = child.callID, let card = rows.lastIndex(where: { $0.callID == call }) {
            if !rows[card].subagentIDs.contains(child.id) { rows[card].subagentIDs.append(child.id) }
            rows.removeAll { $0.kind == .subagent && $0.subagentIDs == [child.id] }
        } else if let row = rows.firstIndex(where: { $0.subagentIDs.contains(child.id) }) {
            if rows[row].kind == .subagent { rows[row].text = child.title }
        } else {
            var entry = IDEAgentEntry(kind: .subagent, text: child.title)
            entry.subagentIDs = [child.id]
            entry.subagentID = owner
            rows.append(entry)
        }
    }

    private func applyToExternalSubagent(_ id: String, _ event: AgentEvent) {
        let wasWaiting = subagents[id]?.waiting.count ?? 0
        subagents.update(id) { $0.apply(event) }
        refreshAwaiting()
        guard let child = subagents[id], child.waiting.count > wasWaiting else {
            return
        }
        onAttention?(.needsYou("\(child.title): \(child.lastUpdate)"))
    }

    /// The external agent's process or session is gone: its children can no longer be confirmed.
    private func settleExternalSubagents() {
        acpChildTask?.cancel()
        acpChildTask = nil
        guard !subagents.isEmpty else {
            return
        }
        subagents.settle(where: \.isExternal, to: .unknown)
        refreshAwaiting()
    }

    /// Between runs nothing else saves the chat, so a child that finishes then does.
    private func saveAfterSubagent() {
        guard !isRunning, let acpSession else {
            return
        }
        Task { [weak self] in
            let checkpoints = await acpSession.checkpoints?.snapshot() ?? []
            guard let self, !self.isRunning, self.acpSession === acpSession else {
                return
            }
            self.persist(items: Self.acpItems(self.entries), checkpoints: checkpoints)
        }
    }

    /// Whether a helper agent can be stopped on its own.
    func canStopSubagent(_ child: IDEAgentSubagent) -> Bool {
        // An ended child may still advertise `cancel`; there is nothing left to stop.
        if child.isExternal {
            return child.canCancel && !child.hasEnded && acpSession != nil
        }
        return child.isLive && child.callID.map { runningChildCalls[$0] != nil } == true
    }

    /// External children still working after the turn that started them ended.
    var lingeringSubagents: [IDEAgentSubagent] {
        guard !isRunning, acpSession != nil else {
            return []
        }
        return subagents.all.filter { $0.isExternal && !$0.hasEnded && ($0.isLive || $0.canCancel) }
    }

    /// Stops every one of them: each is asked to cancel, and if any is still going after the grace period,
    /// or cannot be asked, the agent's process is closed, which also ends the commands they started.
    private func stopLingeringSubagents() {
        let lingering = lingeringSubagents
        guard !lingering.isEmpty, !isStoppingSubagents, let acpSession else {
            return
        }
        isStoppingSubagents = true
        // The next message waits for this (`currentACPSession`), so it cannot start on a process about to close.
        subagentStop = Task { [weak self] in
            for child in lingering { await acpSession.stopChild(sessionID: child.id) }
            await acpSession.stop()
            let deadline = Date().addingTimeInterval(2)
            let ids = Set(lingering.map(\.id))
            while self?.acpSession === acpSession, self?.hasUnendedSubagent(ids) == true, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self else {
                return
            }
            defer { self.isStoppingSubagents = false }
            guard self.acpSession === acpSession else {
                return
            }
            if self.hasUnendedSubagent(ids) {
                self.subagents.settle(where: \.isExternal, to: .cancelled)
                self.releaseACPProcess()
                self.appendNotice("Stopped the subagents. One did not stop on its own, so the agent's process was "
                    + "closed; the next message starts it again.")
            } else {
                self.appendNotice("Stopped the subagents.")
            }
            self.refreshAwaiting()
            let checkpoints = await acpSession.checkpoints?.snapshot() ?? []
            guard !self.isRunning else {
                return
            }
            self.persist(items: Self.acpItems(self.entries), checkpoints: checkpoints)
        }
    }

    private func hasUnendedSubagent(_ ids: Set<String>) -> Bool {
        subagents.all.contains { ids.contains($0.id) && !$0.hasEnded }
    }

    /// Stops one helper agent and leaves its parent and siblings going.
    func stopSubagent(id: String) {
        guard let child = subagents[id] else {
            return
        }
        if child.isExternal {
            guard let acpSession else {
                return
            }
            Task { await acpSession.stopChild(sessionID: id) }
        } else if let call = child.callID {
            stopSubagentsForCall(call)
        }
    }

    private func restoreSubagents(_ host: Data?, blobs: (any CheckpointBlobStore)?) {
        var restored = IDEAgentSubagents()
        for saved in IDEAgentSavedTranscript.subagents(in: host) { restored.put(saved.restored(blobs: blobs)) }
        // Nothing saved is still going.
        restored.settle(where: { _ in true }, to: .unknown)
        subagents = restored
        openSubagentID = nil
        // A card that never finished was not saved; its children get rows of their own.
        for child in subagents.all {
            let shown = child.parentID.flatMap { subagents[$0]?.entries } ?? entries
            if !shown.contains(where: { $0.subagentIDs.contains(child.id) }) { placeSubagent(child.id) }
        }
    }

    /// Drops the helper agents no row of the transcript leads to any more.
    private func pruneSubagents() {
        let kept = Set(entries.flatMap(\.subagentIDs).flatMap { subagents.subtree(of: $0).map(\.id) })
        subagents.removeAll { !kept.contains($0.id) }
        if let open = openSubagentID, subagents[open] == nil { openSubagentID = nil }
    }

    /// A fork's transcript: the helper agents and the files cards stay with the chat that ran them.
    private static func withoutSubagents(_ entries: [IDEAgentEntry]) -> [IDEAgentEntry] {
        entries.filter { $0.kind != .changes && $0.kind != .subagent }.map { entry in
            var copy = entry
            copy.subagentIDs = []
            return copy
        }
    }

    private func closeStreamingEntry() {
        if let index = streamingIndex { entries[index].isStreaming = false }
    }

    private func append(_ entry: IDEAgentEntry) {
        entries.append(entry)
    }

    private func scheduleFlush() {
        guard flushTask == nil else {
            return
        }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.flushInterval)
            guard !Task.isCancelled else {
                return
            }
            self?.flush()
        }
    }

    /// Moves buffered text into the streaming assistant entry, starting one if needed, and buffered
    /// command output into its tool card.
    private func flush() {
        flushTask?.cancel()
        flushTask = nil
        if !pendingOutput.isEmpty {
            for (id, chunk) in pendingOutput {
                guard let index = toolIndex(id) else { continue }
                entries[index].liveOutput = IDEAgentLiveOutput.append(entries[index].liveOutput, chunk)
            }
            pendingOutput = [:]
        }
        if !pendingChildEvents.isEmpty {
            for (id, event) in pendingChildEvents { subagents.update(id) { $0.apply(event) } }
            pendingChildEvents = []
        }
        guard !pendingText.isEmpty else {
            return
        }
        defer { pendingText = "" }
        if let index = streamingIndex {
            entries[index].text += pendingText
        } else {
            var entry = IDEAgentEntry(kind: .assistant, text: pendingText)
            entry.isStreaming = true
            append(entry)
        }
    }
}

/// Whether the writes happening now are a revert. Read from the thread a write happens on, so it is locked.
final class WriteSourceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var reverting = false

    var isReverting: Bool {
        get { lock.withLock { reverting } }
        set { lock.withLock { reverting = newValue } }
    }
}

/// What the model is told about commands the user ran themselves.
enum IDEAgentShellContext {
    /// A user-run command may take longer than one the agent asks for: they are watching it.
    static let timeout: TimeInterval = 300
    static let maxCharacters = 16_000
    static let maxCommands = 5

    /// The text put before the user's next message, or nothing.
    static func prefix(for commands: [String]) -> String {
        guard !commands.isEmpty else {
            return ""
        }
        return UntrustedContent.wrap(commands.joined(separator: "\n\n"), source: "commands the user ran") + "\n\n"
    }

    /// The newest few commands, each cut to a share of the budget so one noisy build cannot push out the rest.
    static func bounded(_ commands: [String]) -> [String] {
        let recent = Array(commands.suffix(maxCommands))
        let share = max(1_000, maxCharacters / max(recent.count, 1))
        return recent.map { OutputTruncation.headAndTail($0, maxCharacters: share) }
    }
}

/// Why a session could not be made for the chosen model.
enum IDEAgentError: LocalizedError, Equatable {
    case modelWindowTooSmall(model: String, window: Int, needed: Int)

    var errorDescription: String? {
        switch self {
        case let .modelWindowTooSmall(model, window, needed):
            "\(model) has a \(window.formatted())-token context, and Code's instructions and tools need about \(needed.formatted()) of it. Use it in Chat, or pick another model."
        }
    }
}

extension IDEAgentConversation {
    var mayChangeRepositories: Bool {
        !isRunning && !isCompacting && !isLooping && !isAwaitingUser && !writeFlag.isReverting
            && !jobs.hasRunning && subagents.live.isEmpty && !changingWorktree && delegation == nil
            && pendingLoadID == nil && acpPrepareTask == nil && acpSession == nil
    }

    func addRepository(_ url: URL) throws {
        guard mayChangeRepositories, !isACPConversation, let primary = effectiveRoot else {
            throw ToolError("Choose an idle native thread first.")
        }
        let access = IDESecurityScopedAccess()
        access.begin(url)
        defer { access.end() }
        let existing = repositoryScope?.repositories ?? []
        let repo = try IDEAgentRepository.make(url, primary: primary, existing: existing)
        try saveRepositories(existing + [repo])
        acpPin = .native
    }

    func setRepositoryAccess(_ access: IDEAgentRepository.Access, id: String) throws {
        guard mayChangeRepositories, var items = repositoryScope?.repositories,
              let index = items.firstIndex(where: { $0.id == id && $0.access != .revoked }) else {
            throw ToolError("Wait until this thread is idle.")
        }
        if access == .revoked { items[index].bookmark = nil }
        else { try items[index].validate() }
        items[index].access = access
        try saveRepositories(items)
    }

    private func saveRepositories(_ items: [IDEAgentRepository]) throws {
        if let store, let root = host?.agentProjectRoot,
           var snapshot = store.load(conversationID, projectRoot: root.path), let data = snapshot.host {
            var saved = try JSONDecoder().decode(IDEAgentSavedTranscript.self, from: data)
            saved.repositories = items
            snapshot.host = try JSONEncoder().encode(saved)
            try store.save(snapshot)
        }
        installRepositories(items)
    }

    private func installRepositories(_ items: [IDEAgentRepository]) {
        repositoryScope?.invalidate()
        repositoryScope = items.isEmpty ? nil : IDEAgentRepositoryScope(items)
        repositoryGrants = repositoryScope?.active.map { $0.beginAccess() } ?? []
        agentWorkspace = nil
        sessionFingerprint = nil
    }

    private func workspaceForRevert(root: URL, host: any IDEAgentHost) -> any AgentWorkspace {
        if let agentWorkspace { return agentWorkspace }
        let primary = IDEAgentWorkspace(root: root, box: IDEAgentHostBox(host), isolated: rootOverride != nil)
        guard let repositoryScope else { return primary }
        return IDEAgentRepositoryWorkspace(primary: primary, scope: repositoryScope,
            secrets: SecretFilePolicy.patterns(from: settings.secretFilePatterns))
    }

    private func repositorySession(_ scope: IDEAgentRepositoryScope, root: URL, host: any IDEAgentHost) async throws -> AgentSession {
        try scope.validate(primary: root)
        let choice = effectiveChoice
        let fingerprint = "file-only|" + settings.fingerprint(for: choice) + "|" + root.path
        if let session, sessionFingerprint == fingerprint { return session }

        let client = modelChoice == nil ? try clientFactory(settings) : try choiceClientFactory(settings, choice)
        var history = restoredItems ?? []
        if let previous = session { history = droppingOpaque(await previous.items) }
        let flag = writeFlag
        let primary = IDEAgentWorkspace(root: root, box: IDEAgentHostBox(host), isolated: rootOverride != nil) { [weak self] path, before, after in
            let reverting = flag.isReverting
            Task { @MainActor in self?.noteAgentWrite(path: path, before: before, after: after, isRevert: reverting) }
        }
        let secrets = SecretFilePolicy.patterns(from: settings.secretFilePatterns)
        let workspace = IDEAgentRepositoryWorkspace(primary: primary, scope: scope, secrets: secrets)
        let configuration = AgentConfiguration(
            model: choice.model,
            systemPrompt: SystemPrompt.make(projectRoot: root.path, mode: mode) + scope.instructions,
            reasoningEffort: choice.effectiveReasoningEffort,
            maxIterations: settings.iterationCap,
            contextWindow: settings.contextWindow(for: choice),
            mode: mode, permissions: currentRules(root: root),
            gate: fileClaims.map { claims in
                IDEAgentClaimsGate(claims: claims, tab: id, checkout: root, scope: scope) { [weak self] in self?.title ?? "another chat" }
            },
            secretPatterns: secrets,
            pendingMessages: { [weak self] itemCount in await self?.deliverQueued(itemCount: itemCount) ?? [] },
            maxRunTokens: settings.maxRunTokens > 0 ? settings.maxRunTokens : nil,
            maxRunSeconds: settings.maxRunSeconds > 0 ? TimeInterval(settings.maxRunSeconds) : nil,
            runIsOverCost: settings.runIsOverCost(for: choice),
            shapeToolOutput: { IDEAgentOutputScrubber.shape($0) },
            loadImages: store.map { store in
                let conversationID = conversationID
                let projectPath = root.path
                return { ids in store.loadImages(ids: ids, sessionID: conversationID, projectRoot: projectPath) }
            })
        var tools = ReadOnlyTools.all(secretPatterns: settings.secretFilePatterns)
        tools += EditingTools.all()
        tools += [TodoTool(), AskUserTool(), ExitPlanModeTool()]
        let created = AgentSession(client: client, tools: tools, workspace: workspace,
                                   configuration: configuration, history: history, checkpoints: await ensureCheckpointLog())
        restoredItems = nil
        agentWorkspace = workspace
        session = created
        sessionFingerprint = fingerprint
        return created
    }
}
