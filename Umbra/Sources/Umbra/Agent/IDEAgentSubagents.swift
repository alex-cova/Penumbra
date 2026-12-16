import AgentKit
import Foundation
// swiftlint:disable file_length

/// A helper agent of a chat: a native `task`/`explore` child, or a child session an external agent
/// announced (ACP subagents). Each is shown on one row of its parent's transcript.
struct IDEAgentSubagent: Identifiable, Equatable {
    enum State: String, Codable {
        case running, waiting, finished, failed, cancelled
        /// The agent has not said, or can no longer say (disconnected, restored from history).
        case unknown
    }

    /// The external agent's session id; a native child's is made from the card that started it.
    let id: String
    /// The child that started this one; nil for the chat's own.
    var parentID: String?
    var title: String
    /// The native agent's name (`general`, `explore`); empty for an external child.
    var agent = ""
    var task = ""
    var state: State = .unknown
    var problem: String?
    var startedAt: Date?
    var updatedAt: Date?
    var finishedAt: Date?
    var lastUpdate = ""
    /// The child's own transcript, newest last, bounded.
    var entries: [IDEAgentEntry] = []
    /// Files it changed, relative to the project where they are inside it.
    var changedFiles: [String] = []
    /// The call that started a native child, for Stop.
    var callID: String?
    /// The external agent says this child can be cancelled on its own.
    var canCancel = false
    var isExternal: Bool

    var isLive: Bool { state == .running || state == .waiting }
    var hasEnded: Bool { state == .finished || state == .failed || state == .cancelled }
    var waiting: [IDEAgentEntry] { entries.filter(\.isWaitingForUser) }

    var stateText: String {
        switch state {
        case .running:
            "Working"
        case .waiting:
            "Waiting for you"
        case .finished:
            "Finished"
        case .failed:
            "Failed"
        case .cancelled:
            "Stopped"
        case .unknown:
            "Status unknown"
        }
    }

    static let maxEntries = 200
    static let maxText = 40_000
    static let maxFiles = 200
}

extension IDEAgentSubagent {
    /// One event of the child's own run.
    mutating func apply(_ event: AgentEvent, now: Date = Date()) {
        guard handled(event, now: now) else {
            return
        }
        updatedAt = now
        refreshWaiting()
    }

    private mutating func handled(_ event: AgentEvent, now: Date) -> Bool {
        switch event {
        case .textDelta, .assistantMessage, .turnRestarted:
            applyMessage(event)
        case .runStarted, .runEnded:
            applyRun(event, now: now)
        case .toolCallStarted, .toolCallArguments, .toolCallOutput, .toolCallOutputSnapshot, .toolCallFinished:
            applyTool(event, now: now)
        case .approvalRequested, .questionAsked:
            applyQuestion(event, now: now)
        default:
            return false
        }
        return true
    }

    private mutating func applyMessage(_ event: AgentEvent) {
        switch event {
        case .textDelta(let delta):
            appendDelta(delta)
        case .assistantMessage(let text):
            replaceStreaming(text)
        case .turnRestarted:
            // The provider resends the whole turn: drop the text of the cut one.
            while entries.last?.kind == .assistant { entries.removeLast() }
        default:
            break
        }
    }

    private mutating func appendDelta(_ delta: String) {
        if let index = entries.indices.last, entries[index].kind == .assistant, entries[index].isStreaming {
            entries[index].text = Self.capped(entries[index].text + delta)
            lastUpdate = Self.line(entries[index].text)
        } else {
            var entry = entry(.assistant, Self.capped(delta))
            entry.isStreaming = true
            append(entry)
            lastUpdate = Self.line(delta)
        }
    }

    private mutating func replaceStreaming(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        if let index = entries.lastIndex(where: { $0.kind == .assistant && $0.isStreaming }) {
            entries[index].text = Self.capped(text)
            entries[index].isStreaming = false
        } else {
            append(entry(.assistant, Self.capped(text)))
        }
        lastUpdate = Self.line(text)
    }

    private mutating func applyRun(_ event: AgentEvent, now: Date) {
        switch event {
        case .runStarted:
            state = .running
            finishedAt = nil
        case .runEnded(let ending):
            finishRun(ending, now: now)
        default:
            break
        }
    }

    private mutating func finishRun(_ ending: RunEnding, now: Date) {
        switch ending {
        case .completed:
            state = .finished
        case .stopped:
            state = .cancelled
        case .failed(let message):
            state = .failed
            problem = message
        default:
            state = .finished
        }
        finishedAt = now
        settle(note: nil)
    }

    private mutating func applyTool(_ event: AgentEvent, now: Date) {
        switch event {
        case let .toolCallStarted(id, name):
            startTool(id: id, name: name, now: now)
        case let .toolCallArguments(id, name, arguments):
            noteToolArguments(id: id, name: name, arguments: arguments)
        case let .toolCallOutput(id, chunk):
            guard let index = callIndex(id) else {
                return
            }
            entries[index].liveOutput = IDEAgentLiveOutput.append(entries[index].liveOutput, chunk, limit: Self.maxText)
        case let .toolCallOutputSnapshot(id, text):
            guard let index = callIndex(id), entries[index].output == nil else {
                return
            }
            entries[index].liveOutput = text
            entries[index].liveOutputIsSnapshot = true
        case let .toolCallFinished(id, name, output):
            finishTool(id: id, name: name, output: output, now: now)
        default:
            break
        }
    }

    private mutating func startTool(id: String, name: String, now: Date) {
        closeStreaming()
        var entry = entry(.toolCall(name: name), "", callID: id)
        entry.toolStartedAt = now
        append(entry)
        lastUpdate = "\(name)…"
    }

    private mutating func noteToolArguments(id: String, name: String, arguments: String) {
        guard let index = callIndex(id) else {
            return
        }
        entries[index].text = Self.capped(arguments)
        entries[index].kind = .toolCall(name: name)
        if IDEAgentTranscriptRows.isCommandTool(name) {
            let input = try? JSONValue(parsing: arguments)
            let cwd = input?["cwd"]?.stringValue ?? input?["workdir"]?.stringValue
            entries[index].workingDirectory = cwd?.isEmpty == false ? cwd : nil
        }
        lastUpdate = IDEAgentToolSummary.title(name: name, arguments: arguments)
    }

    private mutating func finishTool(id: String, name: String, output: ToolOutput, now: Date) {
        guard let index = callIndex(id) else {
            return
        }
        entries[index].output = ToolOutput(Self.capped(output.text), isError: output.isError)
        entries[index].toolFinishedAt = now
        entries[index].approval = nil
        entries[index].question = nil
        if output.isError {
            lastUpdate = "\(name) failed"
        } else if !isExternal {
            addChangedFiles(Self.editedPaths(name: name, arguments: entries[index].text))
        }
    }

    private mutating func applyQuestion(_ event: AgentEvent, now: Date) {
        switch event {
        case .approvalRequested(var request):
            request.title = "[\(title)] \(request.title)"
            let index = callIndex(request.callID) ?? appendCall(request.callID, name: request.toolName, now: now)
            entries[index].approval = request
            lastUpdate = "Wants approval: \(Self.line(request.command))"
        case .questionAsked(let question):
            let index = callIndex(question.callID) ?? appendCall(question.callID, name: "ask_user", now: now)
            entries[index].question = question
            lastUpdate = Self.line(question.question)
        default:
            break
        }
    }
}

extension IDEAgentSubagent {
    /// Takes a waiting card back and records what was chosen.
    mutating func resolve(callID: String, approval outcome: String? = nil, question answer: String? = nil) {
        guard let index = entries.lastIndex(where: { $0.approval?.callID == callID || $0.question?.callID == callID })
        else { return }
        if let outcome, entries[index].approval != nil {
            entries[index].approval = nil
            entries[index].approvalOutcome = outcome
        }
        if let answer, entries[index].question != nil {
            entries[index].question = nil
            entries[index].questionOutcome = answer
        }
        refreshWaiting()
    }

    /// Nothing can answer or finish once the child is gone: cards are taken back and open calls closed.
    mutating func settle(note: String?) {
        closeStreaming()
        for index in entries.indices {
            if entries[index].approval != nil { entries[index].approvalOutcome = "Not answered" }
            if entries[index].question != nil { entries[index].questionOutcome = "Not answered" }
            entries[index].approval = nil
            entries[index].question = nil
        }
        IDEAgentEntry.settlingUnfinishedCalls(&entries)
        if let note { lastUpdate = note }
    }

    mutating func addChangedFiles(_ paths: [String]) {
        for path in paths where !changedFiles.contains(path) && changedFiles.count < Self.maxFiles {
            changedFiles.append(path)
        }
    }

    mutating func refreshWaiting() {
        let isWaiting = entries.contains(where: \.isWaitingForUser)
        if isWaiting, state == .running || state == .unknown {
            state = .waiting
        } else if !isWaiting, state == .waiting {
            state = .running
        }
    }

    private func entry(_ kind: IDEAgentEntry.Kind, _ text: String, callID: String? = nil) -> IDEAgentEntry {
        var entry = IDEAgentEntry(kind: kind, text: text, callID: callID)
        entry.subagentID = id
        return entry
    }

    private func callIndex(_ callID: String) -> Int? {
        entries.lastIndex { $0.callID == callID }
    }

    private mutating func appendCall(_ callID: String, name: String, now: Date) -> Int {
        var entry = entry(.toolCall(name: name), "", callID: callID)
        entry.toolStartedAt = now
        append(entry)
        return entries.count - 1
    }

    private mutating func closeStreaming() {
        if let index = entries.lastIndex(where: \.isStreaming) { entries[index].isStreaming = false }
    }

    /// Appends, dropping the oldest rows past the bound. A waiting card or a child's row is never dropped.
    mutating func append(_ entry: IDEAgentEntry) {
        entries.append(entry)
        while entries.count > Self.maxEntries,
              let oldest = entries.firstIndex(where: { !$0.isWaitingForUser && $0.subagentIDs.isEmpty }) {
            entries.remove(at: oldest)
        }
    }

    private static func capped(_ text: String) -> String {
        text.utf8.count <= maxText ? text : String(text.prefix(maxText)) + "\n[… cut]"
    }

    /// The first line with something on it, short enough for a status line.
    static func line(_ text: String) -> String {
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return first.count > 160 ? String(first.prefix(159)) + "…" : first
    }

    private static func editedPaths(name: String, arguments: String) -> [String] {
        guard ["edit_file", "write_file", "apply_patch"].contains(name),
              let object = (try? JSONValue(parsing: arguments))?.objectValue else { return [] }
        if name == "apply_patch" {
            return object["patch"]?.stringValue.map(IDEAgentTranscriptRows.patchedPaths) ?? []
        }
        return object["path"]?.stringValue.map { [$0] } ?? []
    }

    fileprivate mutating func recordReportedFiles(_ paths: [String], root: URL?) {
        if let root {
            let jail = PathJail(root: root)
            addChangedFiles(paths.map { path in
                (try? jail.resolve(path)).map(jail.relativePath(of:)) ?? path
            })
        } else {
            addChangedFiles(paths)
        }
    }

    fileprivate mutating func recordActivity(_ status: SubagentSessionStatus) {
        switch status.activity {
        case .running, .other:
            state = .running
        case .requiresAction:
            state = .waiting
        case let .idle(reason, error):
            recordIdle(reason: reason, error: error)
        // A lost connection says nothing new about a child that had already ended.
        case .unknown:
            if status.isLive || !hasEnded { state = .unknown }
        case nil:
            break
        }
    }

    private mutating func recordIdle(reason: String?, error: String?) {
        if let error {
            state = .failed
            problem = error
        } else {
            state = reason == "cancelled" ? .cancelled : .finished
        }
    }

    fileprivate mutating func recordLiveness(_ status: SubagentSessionStatus, wasLive: Bool, now: Date) {
        if !status.isLive, isLive { state = .unknown }
        // A card still open means it is waiting, whatever the agent's last word was.
        if entries.contains(where: \.isWaitingForUser), isLive || state == .unknown {
            state = status.isLive ? .waiting : .unknown
        }
        recordFinished(wasLive: wasLive, now: now)
        // Idle or gone: nothing of the last turn is left to answer.
        if !isLive, status.activity != nil { settle(note: nil) }
    }

    private mutating func recordFinished(wasLive: Bool, now: Date) {
        if isLive {
            finishedAt = nil
        } else if wasLive || (finishedAt == nil && state != .unknown) {
            finishedAt = now
        }
    }
}

/// The helper agents of one chat, in the order they appeared. Pure.
struct IDEAgentSubagents: Equatable {
    private(set) var all: [IDEAgentSubagent] = []
    static let maxCount = 256

    var isEmpty: Bool { all.isEmpty }
    var live: [IDEAgentSubagent] { all.filter(\.isLive) }
    var hasWaiting: Bool { all.contains { $0.entries.contains(where: \.isWaitingForUser) } }

    subscript(id: String) -> IDEAgentSubagent? { all.first { $0.id == id } }

    func children(of parentID: String?) -> [IDEAgentSubagent] { all.filter { $0.parentID == parentID } }

    /// The child itself and every child below it, parents first.
    func subtree(of id: String) -> [IDEAgentSubagent] {
        guard let root = self[id] else {
            return []
        }
        var found = [root]
        var next = 0
        while next < found.count {
            let parent = found[next].id
            found += all.filter { child in child.parentID == parent && !found.contains { $0.id == child.id } }
            next += 1
        }
        return found
    }

    /// The path from the chat's own child down to `id`, for the breadcrumb.
    func path(to id: String) -> [IDEAgentSubagent] {
        var path: [IDEAgentSubagent] = []
        var next: String? = id
        while let current = next, let child = self[current], !path.contains(where: { $0.id == current }) {
            path.insert(child, at: 0)
            next = child.parentID
        }
        return path
    }

    /// Adds or replaces a child. Returns false when the chat already holds as many as it keeps.
    @discardableResult
    mutating func put(_ child: IDEAgentSubagent) -> Bool {
        if let index = all.firstIndex(where: { $0.id == child.id }) {
            all[index] = child
        } else if all.count < Self.maxCount {
            all.append(child)
        } else {
            return false
        }
        return true
    }

    mutating func update(_ id: String, _ change: (inout IDEAgentSubagent) -> Void) {
        guard let index = all.firstIndex(where: { $0.id == id }) else {
            return
        }
        change(&all[index])
    }

    mutating func updateAll(_ change: (inout IDEAgentSubagent) -> Void) {
        for index in all.indices { change(&all[index]) }
    }

    mutating func removeAll(where drop: (IDEAgentSubagent) -> Bool) { all.removeAll(where: drop) }

    /// An external agent's report of one of its child sessions.
    mutating func note(_ status: SubagentSessionStatus, root: URL?, now: Date = Date()) {
        var child = self[status.id] ?? IDEAgentSubagent(
            id: status.id, parentID: nil, title: "Subagent", startedAt: status.isLive ? now : nil, isExternal: true)
        child.parentID = self[status.parentID] == nil ? nil : status.parentID
        if let title = status.title, !title.isEmpty { child.title = title }
        if let description = status.description { child.task = description }
        child.canCancel = status.canCancel
        child.recordReportedFiles(status.changedFiles, root: root)
        let wasLive = child.isLive
        child.recordActivity(status)
        child.recordLiveness(status, wasLive: wasLive, now: now)
        if child.lastUpdate.isEmpty, let message = status.lastMessage {
            child.lastUpdate = IDEAgentSubagent.line(message)
        }
        child.updatedAt = now
        put(child)
    }

    /// The connection or the run that held these children is gone.
    mutating func settle(where match: (IDEAgentSubagent) -> Bool, to state: IDEAgentSubagent.State, now: Date = Date()) {
        updateAll { child in
            guard match(child) else {
                return
            }
            child.canCancel = false
            guard child.isLive || child.entries.contains(where: \.isWaitingForUser) else {
                return
            }
            child.state = state
            child.finishedAt = now
            child.settle(note: nil)
        }
    }
}
