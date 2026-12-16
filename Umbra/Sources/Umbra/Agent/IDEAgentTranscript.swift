import AgentKit
import Foundation

/// One row of the panel's transcript.
struct IDEAgentEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case user
        case assistant
        case toolCall(name: String)
        case notice
        case error
        /// "N files changed" for one run, with Show Diff and Revert Run.
        case changes
        /// A child session an external agent announced that no call of the transcript stands for.
        case subagent
    }

    var id = UUID()
    var kind: Kind
    /// The message text, or a tool call's arguments as JSON.
    var text: String
    /// Set for tool calls once the call finishes.
    var callID: String?
    var output: ToolOutput?
    /// Still receiving text; shown plain until it completes, then rendered as Markdown.
    var isStreaming = false
    /// For `.changes`: the run, the files it changed, and what Revert did not touch.
    var run: RunID?
    var fileChanges: [IDEAgentFileChange] = []
    var conflicts: [IDEAgentFileChange] = []
    var isReverted = false
    var isReviewOnly = false
    var changeScanLimited = false
    /// For a tool call waiting on the user: what is being asked.
    var approval: ApprovalRequest?
    /// For `ask_user`: the question waiting for an answer, and the answer once given ("Skipped" if dismissed).
    var question: UserQuestion?
    var questionOutcome: String?
    /// For an external agent's `elicitation/create`: the free-text prompt waiting for an answer.
    var elicitation: ACPElicitationPrompt?
    var elicitationOutcome: String?
    /// What the user chose, once they did: "Approved", "Edited and approved" or "Denied".
    var approvalOutcome: String?
    /// A command's output as it arrives; the card shows it in full while the model gets a summary.
    var liveOutput = ""
    var liveOutputIsSnapshot = false
    var toolStartedAt: Date?
    var toolFinishedAt: Date?
    var workingDirectory: String?

    var displayedOutput: String? {
        if liveOutput.isEmpty || (liveOutputIsSnapshot && output?.text.isEmpty == false) {
            return output?.text
        }
        if case .toolCall(let name) = kind, name == "run_command",
           let verdict = output?.text.split(separator: "\n").last,
           ["[exit code ", "[timed out ", "[cancelled ", "[killed by signal "].contains(where: { verdict.hasPrefix($0) }),
           !liveOutput.hasSuffix(verdict) {
            return liveOutput + (liveOutput.hasSuffix("\n") ? "" : "\n") + verdict
        }
        return liveOutput
    }
    /// For a user message that was a command or skill: the text the model was sent. The row shows what was typed.
    var detail: String?
    /// For a user message: what its `@` mentions attached (`src/A.java · 2.1 KB`).
    var attachments: [String] = []
    /// For a user message: its place in the session's history (the index of its `.user` item), which
    /// is what rewinding cuts at. `nil` once compaction has moved things.
    var itemIndex: Int?
    /// For `exit_plan_mode`: the plan waiting for the user's decision.
    var plan: String?
    /// What the user decided about it: "Approved · Accept Edits", or "Changes requested".
    var planOutcome: String?
    /// For an error: the send never reached the model, and Retry will try the same message again.
    var canRetry = false
    /// For the notice of an interrupted run: the saved steps are in the history, and Resume carries on from them.
    var canResume = false
    /// For the notice of an MCP server that needs signing in. Not saved with the chat.
    var mcpSignIn: IDEMCPSignInTarget?

    /// The helper agents this row shows (`IDEAgentSubagents`): a `.subagent` row's one, a call's children.
    var subagentIDs: [String] = []
    /// For a row inside a helper agent's own transcript: that agent. Its cards are answered to it.
    var subagentID: String?

    var isFinishedToolCall: Bool { output != nil }

    /// An approval, question, elicitation or plan that is still open on this row.
    var isWaitingForUser: Bool { approval != nil || question != nil || elicitation != nil || plan != nil }
}

/// A request that failed with something worth retrying and waits to be sent again.
struct IDEAgentRetryState: Equatable {
    var attempt: Int
    var nextAttemptAt: Date
    /// The rate limit the provider said is used up ("requests" or "tokens"), when it said so.
    var exhaustedLimit: String?

    var title: String {
        exhaustedLimit.map { "The provider's \($0) rate limit is used up" } ?? "The provider is busy or unreachable"
    }

    /// "Retrying in 12 s (try 2)", "Retrying in 3 min (try 1)", or "Retrying now…" once the time has come.
    func countdown(now: Date) -> String {
        let seconds = Int(nextAttemptAt.timeIntervalSince(now).rounded(.up))
        if seconds <= 0 {
            return "Retrying now…"
        }
        let wait = seconds < 90 ? "\(seconds) s" : "\((seconds + 30) / 60) min"
        return "Retrying in \(wait) (try \(attempt))"
    }

    /// The events that belong to the wait itself; anything else means it is over.
    static func keeps(_ event: AgentEvent) -> Bool {
        switch event {
        case .retryScheduled, .turnRestarted, .rateLimit:
            true
        default:
            false
        }
    }
}

extension IDEAgentEntry {
    /// What a tool card says when its run ended without the call reporting a result (an external agent that
    /// disconnected or was stopped mid-call, an app that closed). Without it the card would spin forever.
    static let unfinishedCallNote = "No result: the run ended before this call finished. It may have partly run."

    /// Gives every unfinished tool card an outcome. A plan card keeps its own handling.
    static func settlingUnfinishedCalls(_ entries: inout [IDEAgentEntry]) {
        for index in entries.indices {
            guard case .toolCall = entries[index].kind, entries[index].output == nil, entries[index].plan == nil
            else { continue }
            let log = entries[index].liveOutputIsSnapshot ? entries[index].liveOutput : ""
            let text = log.isEmpty ? unfinishedCallNote : log + (log.hasSuffix("\n") ? "" : "\n") + unfinishedCallNote
            entries[index].output = ToolOutput(text, isError: true)
        }
    }
}

/// A failed send the user can try again: the provider was not there, or the connection dropped.
/// Automatic retries cover rate limits and server errors; these are the ones that stop the run.
enum IDEAgentNetworkFailure {
    static func offersRetry(_ message: String) -> Bool {
        message.hasPrefix("Could not connect to ")
            || message.hasPrefix("The connection to the API was lost")
            || message.hasPrefix("Ollama isn't running")
    }
}

/// A command's live output, kept to the most recent part so a chatty build can't grow the transcript
/// without bound.
enum IDEAgentLiveOutput {
    static let limit = 200_000

    static func append(_ existing: String, _ chunk: String, limit: Int = limit) -> String {
        let combined = existing + chunk
        guard combined.count > limit else {
            return combined
        }
        let kept = combined.suffix(limit)
        // Start on a whole line, and say that the start is gone.
        let body = kept.firstIndex(of: "\n").map { kept[kept.index(after: $0)...] } ?? kept
        return "[… earlier output not shown …]\n" + body
    }
}

/// A file a run changed. `original` is the text before the run (`nil`: the run created the file).
struct IDEAgentFileChange: Equatable, Identifiable {
    var path: String
    var original: String?
    var observedHash: UInt64?
    var inferredFromDisk = false
    var isDeletion = false
    var possibleRenameFrom: String?
    var renamedFrom: String?

    var id: String { path }
    var isCreation: Bool { original == nil }
}

/// One-line titles for tool-call cards, built from the arguments the model sent.
enum IDEAgentToolSummary {
    static func title(name: String, arguments: String) -> String {
        if ACPToolCall.isCommandName(name), name != "run_command" {
            return commandLine(name: name, arguments: arguments).map { "Run command  \($0)" } ?? "Run command"
        }
        guard let object = (try? JSONValue(parsing: arguments))?.objectValue else {
            return name
        }
        guard let detail = detail(name: name, object: object), !detail.isEmpty else {
            return name
        }
        return "\(name)  \(detail)"
    }

    private static func detail(name: String, object: [String: JSONValue]) -> String? {
        switch name {
        case "read_file":
            [object["path"]?.stringValue, lineRange(object)].compactMap { $0 }.joined(separator: " ")
        case "list_dir":
            object["path"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "."
        case "glob":
            object["pattern"]?.stringValue
        case "grep":
            object["pattern"]?.stringValue.map { "“\($0)”" }
        case "web_search":
            object["query"]?.stringValue.map { "“\($0)”" }
        case "diagnostics", "edit_file", "write_file":
            object["path"]?.stringValue
        case "show_file":
            if let path = object["path"]?.stringValue {
                object["line"]?.intValue.map { "\(path):\($0)" } ?? path
            } else {
                nil
            }
        case "ask_user":
            object["question"]?.stringValue
        case "todo":
            object["items"]?.arrayValue.map { "\($0.count) \($0.count == 1 ? "item" : "items")" }
        case "run_command":
            object["command"]?.stringValue
        case "task":
            if let description = object["description"]?.stringValue, !description.isEmpty {
                object["agent"]?.stringValue.map { "\(description) (\($0))" } ?? description
            } else {
                object["agent"]?.stringValue
            }
        case "explore":
            object["task"]?.stringValue.map { String($0.prefix(80)) }
        case "gradle":
            object["tasks"]?.arrayValue?.compactMap(\.stringValue).joined(separator: " ")
        case "run_tests":
            ((object["module"]?.stringValue.map { [$0] } ?? [])
                + (object["tests"]?.arrayValue?.compactMap(\.stringValue) ?? [])).joined(separator: " ")
        default:
            nil
        }
    }

    /// The shell line behind a command tool (`run_command`, `gradle`, `run_tests`), or nil for the others.
    static func commandLine(name: String, arguments: String) -> String? {
        guard let object = (try? JSONValue(parsing: arguments))?.objectValue else {
            return nil
        }
        if ACPToolCall.isCommandName(name) {
            let command = object["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return command.flatMap { $0.isEmpty ? nil : $0 }
        }
        switch name {
        case "gradle":
            let tasks = object["tasks"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard !tasks.isEmpty else {
                return nil
            }
            let options = object["options"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return (["gradle"] + tasks + options).joined(separator: " ")
        case "run_tests":
            let module = object["module"]?.stringValue ?? ""
            let filters = object["tests"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let task = module.isEmpty ? "test" : (module.hasSuffix(":") ? module : module + ":") + "test"
            return (["gradle", task] + filters.flatMap { ["--tests", $0] }).joined(separator: " ")
        default:
            return nil
        }
    }

    private static func lineRange(_ object: [String: JSONValue]) -> String? {
        guard let offset = object["offset"]?.intValue else {
            return nil
        }
        if let limit = object["limit"]?.intValue {
            return ":\(offset)–\(offset + limit - 1)"
        }
        return ":\(offset)"
    }

    /// The notice shown when the loop asks the model to carry on after a cut-off response.
    static func continuationNotice(_ reason: ContinuationReason, attempt: Int) -> String {
        switch reason {
        case .outputLimit:
            "The reply hit the model's output limit. Asking it to continue (try \(attempt))."
        case .interrupted:
            "The connection dropped while the model was answering. Asking it to carry on (try \(attempt))."
        }
    }

    /// The status line while a failed request waits to be sent again.
    /// `rateLimit` is what the failed response reported (Meta and OpenAI send `x-ratelimit-*`): when a
    /// limit is used up the line says so instead of the generic "busy or unreachable".
    static func retryStatus(attempt: Int, delay: TimeInterval, rateLimit: RateLimitStatus? = nil) -> String {
        let seconds = Int(delay.rounded(.up))
        if seconds < 2 {
            return "Retrying…"
        }
        let wait = seconds < 90 ? "\(seconds) s" : "\((seconds + 30) / 60) min"
        if let used = rateLimit?.exhausted {
            return "The provider's \(used) rate limit is used up. Retrying in \(wait) (try \(attempt))…"
        }
        return "The provider is busy or unreachable. Retrying in \(wait) (try \(attempt))…"
    }

    static func endingMessage(_ ending: RunEnding, iterationLimit: Int) -> (text: String, isError: Bool)? {
        switch ending {
        case .completed:
            nil
        case .stopped:
            ("Stopped.", false)
        case .lengthLimit:
            ("The model reached its output limit. Send “continue” to go on.", false)
        case .contentFiltered:
            ("The response was blocked by the provider's content filter.", true)
        case .degenerateOutput:
            ("Stopped: the model started repeating itself. Try rephrasing, or choose a larger or instruction-tuned model.", true)
        case .iterationCap:
            ("Paused after \(iterationLimit) steps. Send “continue” to go on.", false)
        case .budget:
            ("Paused: the run reached its token, time or cost budget. Send “continue” to go on.", false)
        case .repeatedCall(let name):
            ("Stopped: the model kept repeating the same \(name) call.", true)
        case .failed(let message):
            (message, true)
        }
    }
}
