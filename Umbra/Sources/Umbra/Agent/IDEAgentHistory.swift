import AgentKit
import Foundation

/// The part of a transcript row that survives a restart. Live output, approval cards and the
/// "files changed" card do not: the checkpoints behind them are in memory, so Revert would not work.
struct IDEAgentPersistedEntry: Codable, Equatable {
    enum Kind: String, Codable { case user, assistant, toolCall, notice, error, changes }

    var promptID: UUID?
    var kind: Kind
    var text: String
    var toolName: String?
    var callID: String?
    var outputText: String?
    // legacy absent key
    // swiftlint:disable:next discouraged_optional_boolean
    var outputIsError: Bool?
    var detail: String?
    var attachments: [String]?
    var planOutcome: String?
    var itemIndex: Int?
    var toolStartedAt: Date?
    var toolFinishedAt: Date?
    var workingDirectory: String?
    // legacy absent key
    /// Set on an error the user can retry. Absent on older transcripts.
    var canRetry: Bool? // swiftlint:disable:this discouraged_optional_boolean
    // legacy absent key
    /// Set on the notice of an interrupted run that can still be resumed.
    var canResume: Bool? // swiftlint:disable:this discouraged_optional_boolean
    /// For the "files changed" card: the run, its files, which of them the run created, and whether it was reverted.
    var run: UUID?
    var paths: [String]?
    var created: [String]?
    // legacy absent key
    // swiftlint:disable:next discouraged_optional_boolean
    var isReverted: Bool?
    // legacy absent key
    // swiftlint:disable:next discouraged_optional_boolean
    var isReviewOnly: Bool?
    // legacy absent key
    // swiftlint:disable:next discouraged_optional_boolean
    var changeScanLimited: Bool?
    var inferredPaths: Set<String>?
    var deletedPaths: Set<String>?
    var possibleRenames: [String: String]?
    var renames: [String: String]?
    /// The helper agents the row shows. A `.subagent` row is saved as a notice, which older builds read.
    var subagents: [String]?

    init?(_ entry: IDEAgentEntry) {
        text = entry.text
        callID = entry.callID
        detail = entry.detail
        attachments = entry.attachments.isEmpty ? nil : entry.attachments
        itemIndex = entry.itemIndex
        subagents = entry.subagentIDs.isEmpty ? nil : entry.subagentIDs
        kind = .notice
        if applySimple(entry) {
            return
        }
        guard applyStored(entry) else {
            return nil
        }
    }

    private mutating func applySimple(_ entry: IDEAgentEntry) -> Bool {
        switch entry.kind {
        case .subagent:
            kind = .notice
        case .user:
            kind = .user
            promptID = entry.id
        case .assistant:
            kind = .assistant
        case .notice:
            kind = .notice
            toolFinishedAt = entry.toolFinishedAt
        case .error:
            kind = .error
            if entry.canRetry { canRetry = true }
            if entry.canResume { canResume = true }
        default:
            return false
        }
        return true
    }

    private mutating func applyStored(_ entry: IDEAgentEntry) -> Bool {
        switch entry.kind {
        case .changes:
            return applyChanges(entry)
        case .toolCall(let name):
            return applyToolCall(entry, name: name)
        default:
            return false
        }
    }

    /// The card is kept only for a run whose originals are on disk (see `restoredEntry`).
    private mutating func applyChanges(_ entry: IDEAgentEntry) -> Bool {
        guard let run = entry.run, !entry.fileChanges.isEmpty else {
            return false
        }
        kind = .changes
        self.run = run
        paths = entry.fileChanges.map(\.path)
        created = entry.fileChanges.filter(\.isCreation).map(\.path)
        isReverted = entry.isReverted
        if entry.isReviewOnly { isReviewOnly = true }
        if entry.changeScanLimited { changeScanLimited = true }
        inferredPaths = Set(entry.fileChanges.filter(\.inferredFromDisk).map(\.path))
        deletedPaths = Set(entry.fileChanges.filter(\.isDeletion).map(\.path))
        possibleRenames = Dictionary(uniqueKeysWithValues: entry.fileChanges.compactMap { change in
            change.possibleRenameFrom.map { (change.path, $0) }
        })
        renames = Dictionary(uniqueKeysWithValues: entry.fileChanges.compactMap { change in
            change.renamedFrom.map { (change.path, $0) }
        })
        return true
    }

    /// A call that never finished (the app quit mid-run) has nothing worth showing.
    private mutating func applyToolCall(_ entry: IDEAgentEntry, name: String) -> Bool {
        guard let output = entry.output else {
            return false
        }
        kind = .toolCall
        toolName = name
        outputText = output.text
        outputIsError = output.isError
        planOutcome = entry.planOutcome
        toolStartedAt = entry.toolStartedAt
        toolFinishedAt = entry.toolFinishedAt
        workingDirectory = entry.workingDirectory
        return true
    }

    /// The row for the transcript. A "files changed" card needs the originals from `blobs`, so it comes
    /// back only when they are all there: without them neither Show Diff nor Revert could work.
    func restoredEntry(blobs: (any CheckpointBlobStore)?) -> IDEAgentEntry? {
        guard kind == .changes else {
            return entry
        }
        guard let run, let paths, !paths.isEmpty else {
            return nil
        }
        let created = Set(self.created ?? [])
        var changes: [IDEAgentFileChange] = []
        for path in paths {
            if created.contains(path) {
                changes.append(IDEAgentFileChange(path: path, original: nil))
            } else if let original = blobs?.get(run: run, path: path) {
                changes.append(IDEAgentFileChange(path: path, original: original))
            } else {
                return nil
            }
        }
        var entry = IDEAgentEntry(kind: .changes, text: "")
        entry.run = run
        entry.fileChanges = changes.map { change in
            var restored = change
            restored.inferredFromDisk = inferredPaths?.contains(change.path) == true
            restored.isDeletion = deletedPaths?.contains(change.path) == true
            restored.possibleRenameFrom = possibleRenames?[change.path]
            restored.renamedFrom = renames?[change.path]
            return restored
        }
        entry.isReverted = isReverted ?? false
        entry.isReviewOnly = isReviewOnly ?? false
        entry.changeScanLimited = changeScanLimited ?? false
        return entry
    }

    var entry: IDEAgentEntry {
        switch kind {
        case .changes:
            IDEAgentEntry(kind: .changes, text: "")
        case .user:
            {
                var entry = IDEAgentEntry(id: promptID ?? UUID(), kind: .user, text: text)
                entry.detail = detail
                entry.attachments = attachments ?? []
                entry.itemIndex = itemIndex
                return entry
            }()
        case .assistant:
            IDEAgentEntry(kind: .assistant, text: text)
        case .notice:
            {
                var entry = IDEAgentEntry(kind: subagents == nil ? .notice : .subagent, text: text)
                entry.subagentIDs = subagents ?? []
                entry.toolFinishedAt = toolFinishedAt
                return entry
            }()
        case .error:
            {
                var entry = IDEAgentEntry(kind: .error, text: text)
                entry.canRetry = canRetry ?? false
                entry.canResume = canResume ?? false
                return entry
            }()
        case .toolCall:
            {
                var entry = IDEAgentEntry(kind: .toolCall(name: toolName ?? "tool"), text: text, callID: callID)
                entry.output = ToolOutput(outputText ?? "", isError: outputIsError ?? false)
                entry.planOutcome = planOutcome
                entry.toolStartedAt = toolStartedAt
                entry.toolFinishedAt = toolFinishedAt
                entry.workingDirectory = workingDirectory
                entry.subagentIDs = subagents ?? []
                return entry
            }()
        }
    }

    static func encode(_ entries: [IDEAgentEntry]) -> Data? {
        try? JSONEncoder().encode(entries.compactMap(Self.init))
    }

    static func decode(_ data: Data?) -> [IDEAgentEntry] {
        guard let data, let persisted = try? JSONDecoder().decode([Self].self, from: data) else {
            return []
        }
        return persisted.map(\.entry)
    }
}

extension IDEAgentSavedTranscript {
    static func encode(
        entries: [IDEAgentEntry], cost: Double?, todos: [TodoItem] = [], customTitle: String? = nil, checkpoints: [RunSnapshot] = [],
        modelChoice: IDEAIModelChoice? = nil, runInProgress: Bool = false, queued: [String] = [], chatRoot: String? = nil,
        repositories: [IDEAgentRepository]? = nil,
        acpPinnedAgentID: UUID? = nil, acpPinnedNative: Bool = false, acpSessionID: String? = nil,
        acpLaunchFingerprint: String? = nil, conversationArchive: [HandoffTurn] = [],
        usageByModel: [String: TokenUsage] = [:], subagents: [IDEAgentSubagent] = [], jobs: [IDEAgentPersistedJob] = [],
        recentRuns: [IDEAgentConversation.RecentRun] = [], delegation: IDEAgentDelegation? = nil
    ) -> Data? {
        try? JSONEncoder().encode(IDEAgentSavedTranscript(
            entries: entries.compactMap(IDEAgentPersistedEntry.init), cost: cost, todos: todos.isEmpty ? nil : todos,
            customTitle: customTitle?.isEmpty == false ? customTitle : nil, modelChoice: modelChoice,
            checkpoints: checkpoints.isEmpty ? nil : checkpoints, chatRoot: chatRoot, repositories: repositories,
            runInProgress: runInProgress ? true : nil, queued: runInProgress && !queued.isEmpty ? queued : nil,
            acpPinnedAgentID: acpPinnedAgentID, acpPinnedNative: acpPinnedNative ? true : nil,
            acpSessionID: acpSessionID, acpLaunchFingerprint: acpLaunchFingerprint,
            conversationArchive: conversationArchive.isEmpty ? nil : conversationArchive,
            usageByModel: usageByModel.isEmpty ? nil : usageByModel,
            subagents: subagents.isEmpty ? nil : subagents.map(IDEAgentPersistedSubagent.init),
            recentRuns: recentRuns.isEmpty ? nil : recentRuns, jobs: jobs.isEmpty ? nil : jobs, delegation: delegation))
    }

    static func subagents(in data: Data?) -> [IDEAgentPersistedSubagent] {
        data.flatMap { try? JSONDecoder().decode(IDEAgentSavedTranscript.self, from: $0) }?.subagents ?? []
    }

    static func activity(in data: Data?) -> (jobs: [IDEAgentPersistedJob], runs: [IDEAgentConversation.RecentRun]) {
        let saved = data.flatMap { try? JSONDecoder().decode(IDEAgentSavedTranscript.self, from: $0) }
        return (saved?.jobs ?? [], saved?.recentRuns ?? [])
    }

    static func jobs(in data: Data?) -> [IDEAgentPersistedJob] { activity(in: data).jobs }

    /// A blob from before cost was saved is a bare array of rows; it reads as having no known cost.
    static func decode(_ data: Data?) -> (
        entries: [IDEAgentPersistedEntry], cost: Double?, todos: [TodoItem], customTitle: String?, checkpoints: [RunSnapshot],
        modelChoice: IDEAIModelChoice?, runInProgress: Bool, queued: [String], chatRoot: String?,
        acpPinnedAgentID: UUID?, acpPinnedNative: Bool, acpSessionID: String?, acpLaunchFingerprint: String?,
        conversationArchive: [HandoffTurn], usageByModel: [String: TokenUsage], delegation: IDEAgentDelegation?,
        repositories: [IDEAgentRepository]
    ) {
        guard let data else {
            return ([], 0, [], nil, [], nil, false, [], nil, nil, false, nil, nil, [], [:], nil, [])
        }
        if let saved = try? JSONDecoder().decode(IDEAgentSavedTranscript.self, from: data) {
            return (
                saved.entries, saved.cost, saved.todos ?? [], saved.customTitle, saved.checkpoints ?? [], saved.modelChoice,
                saved.runInProgress ?? false, saved.queued ?? [], saved.chatRoot,
                saved.acpPinnedAgentID, saved.acpPinnedNative ?? false, saved.acpSessionID, saved.acpLaunchFingerprint,
                saved.conversationArchive ?? [], saved.usageByModel ?? [:], saved.delegation, saved.repositories ?? [])
        }
        if let rows = try? JSONDecoder().decode([IDEAgentPersistedEntry].self, from: data) {
            return (rows, nil, [], nil, [], nil, false, [], nil, nil, false, nil, nil, [], [:], nil, [])
        }
        return ([], 0, [], nil, [], nil, false, [], nil, nil, false, nil, nil, [], [:], nil, [])
    }
}

/// A helper agent as saved with its chat. Cards and live state do not survive; the transcript does.
struct IDEAgentPersistedSubagent: Codable, Equatable {
    var id: String
    var parentID: String?
    var title: String
    var agent: String
    var task: String
    var state: IDEAgentSubagent.State
    var problem: String?
    var startedAt: Date?
    var updatedAt: Date?
    var finishedAt: Date?
    var lastUpdate: String
    var entries: [IDEAgentPersistedEntry]
    var changedFiles: [String]
    var callID: String?
    var isExternal: Bool

    static let maxSavedEntries = 100

    init(_ child: IDEAgentSubagent) {
        id = child.id
        parentID = child.parentID
        title = child.title
        agent = child.agent
        task = child.task
        state = child.state
        problem = child.problem
        startedAt = child.startedAt
        updatedAt = child.updatedAt
        finishedAt = child.finishedAt
        lastUpdate = child.lastUpdate
        entries = child.entries.suffix(Self.maxSavedEntries).compactMap(IDEAgentPersistedEntry.init)
        changedFiles = child.changedFiles
        callID = child.callID
        isExternal = child.isExternal
    }

    func restored(blobs: (any CheckpointBlobStore)?) -> IDEAgentSubagent {
        var child = IDEAgentSubagent(id: id, parentID: parentID, title: title, isExternal: isExternal)
        child.agent = agent
        child.task = task
        child.state = state
        child.problem = problem
        child.startedAt = startedAt
        child.updatedAt = updatedAt
        child.finishedAt = finishedAt
        child.lastUpdate = lastUpdate
        child.entries = entries.compactMap { saved in
            var entry = saved.restoredEntry(blobs: blobs)
            entry?.subagentID = id
            return entry
        }
        child.changedFiles = changedFiles
        child.callID = callID
        return child
    }
}
