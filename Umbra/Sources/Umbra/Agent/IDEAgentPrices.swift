import AgentKit
import Foundation

/// What a hosted model costs per million tokens, so the panel can show an estimate. Local models
/// and models the table doesn't know get no cost at all: a wrong number is worse than none.
///
/// The built-in rows are a starting point (the GPT rows written down on 2026-10-04, the Claude rows on 2026-10-21) and are not checked
/// against any provider's current price page; providers change prices, so Settings ▸ Agent holds
/// the table as editable text. The panel labels the figure an estimate.
struct IDEAgentPrices: Equatable {
    struct Entry: Equatable {
        var prefix: String
        /// US dollars per million tokens.
        var input: Double
        var cachedInput: Double
        var output: Double
    }

    var entries: [Entry]

    static let defaultText = """
    # model prefix, input, cached input, output (US dollars per million tokens)
    gpt-5 1.25 0.125 10.00
    gpt-4.1 2.00 0.50 8.00
    gpt-4o 2.50 1.25 10.00
    claude-fable-5 10.00 0.25 50.00
    claude-opus-5-5 4.00 0.20 20.00
    claude-opus-5 5.00 0.50 25.00
    claude-opus-4 5.00 0.50 25.00
    claude-sonnet-5 2.00 0.20 10.00
    claude-sonnet-4-6 3.00 0.30 15.00
    claude-haiku-5 0.10 0.01 0.50
    claude-haiku-4-5 1.00 0.10 5.00
    muse-wonder-1.0 4.00 0.20 20.00
    muse-spark 1.25 0.15 4.25
    muse-spark-1.3-contributor 0.10 0.002 0.20
    muse-spark-1.2-contributor 0.10 0.002 0.20
    muse-spark-1.1-contributor 0.10 0.002 0.20
    """

    /// Earlier built-in tables. A saved table equal to one of these was never edited, so it moves to the current one.
    static let supersededDefaultTexts = [
        """
        # model prefix, input, cached input, output (US dollars per million tokens)
        gpt-5 1.25 0.125 10.00
        gpt-4.1 2.00 0.50 8.00
        gpt-4o 2.50 1.25 10.00
        """,
        """
        # model prefix, input, cached input, output (US dollars per million tokens)
        gpt-5 1.25 0.125 10.00
        gpt-4.1 2.00 0.50 8.00
        gpt-4o 2.50 1.25 10.00
        claude-fable-5 10.00 0.25 50.00
        claude-opus-5-5 4.00 0.20 20.00
        claude-opus-5 5.00 0.50 25.00
        claude-opus-4 5.00 0.50 25.00
        claude-sonnet-5 2.00 0.20 10.00
        claude-sonnet-4-6 3.00 0.30 15.00
        claude-haiku-5 0.10 0.01 0.50
        claude-haiku-4-5 1.00 0.10 5.00
        """,
    ]

    static let `default` = IDEAgentPrices(text: defaultText)

    /// One entry per line: `prefix input cachedInput output`. `#` starts a comment; a line that
    /// doesn't parse is skipped.
    init(text: String) {
        entries = text.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }).map(String.init)
            guard parts.count == 4, let input = Double(parts[1]), let cached = Double(parts[2]), let output = Double(parts[3]),
                  input >= 0, cached >= 0, output >= 0
            else { return nil }
            return Entry(prefix: parts[0].lowercased(), input: input, cachedInput: cached, output: output)
        }
    }

    init(entries: [Entry]) { self.entries = entries }

    /// The longest matching prefix wins, so `gpt-4o-mini` can have its own row beside `gpt-4o`.
    func entry(for model: String) -> Entry? {
        let name = model.lowercased()
        return entries.filter { name.hasPrefix($0.prefix) }.max { $0.prefix.count < $1.prefix.count }
    }

    /// Dollars for one turn's usage. Cached tokens are part of the input count; reasoning tokens part of the output.
    func cost(of usage: TokenUsage, model: String) -> Double? {
        guard let entry = entry(for: model) else { return nil }
        let cached = min(usage.cachedInputTokens, usage.inputTokens)
        let fresh = usage.inputTokens - cached
        return (Double(fresh) * entry.input + Double(cached) * entry.cachedInput + Double(usage.outputTokens) * entry.output) / 1_000_000
    }

    static func format(_ dollars: Double) -> String {
        if dollars < 0.005 { return "<$0.01" }
        return "$" + String(format: dollars < 10 ? "%.2f" : "%.1f", dollars)
    }
}

/// What the host blob of a saved conversation holds: the transcript, and what it cost so far.
struct IDEAgentSavedTranscript: Codable {
    var entries: [IDEAgentPersistedEntry]
    /// `nil` when any turn had no known price; a total that leaves turns out would be misleading.
    var cost: Double?
    /// The model's checklist, which the history alone may no longer show after compaction.
    var todos: [TodoItem]?
    /// The name the user gave the chat's tab.
    var customTitle: String?
    /// The model this chat was given in AI mode; `nil` follows the global agent settings.
    var modelChoice: IDEAIModelChoice?
    /// The runs that changed files, so Revert Run still works after a relaunch (their originals are on disk).
    var checkpoints: [RunSnapshot]?
    /// The worktree checkout this chat was bound to, as a path; absent for window-root chats and
    /// older files.
    var chatRoot: String?
    /// A run was going when this was written and nothing wrote the end of it: the app was closed (or
    /// died) in the middle. Reading it back offers Resume. Absent on older files.
    var runInProgress: Bool?
    /// Messages written during that run and not yet delivered, so a quit does not lose them.
    var queued: [String]?
    /// The ACP agent this transcript is bound to. Absent on older files, which follow the default.
    var acpPinnedAgentID: UUID? = nil
    /// True when the chat was bound to Umbra Native, so a later ACP default does not take it.
    var acpPinnedNative: Bool? = nil
    /// The external agent's session id, when that agent advertised `session/load`. An id is not
    /// proof the session still exists; the next connection checks, and a failure starts a new one.
    var acpSessionID: String? = nil
    /// Agent, command, arguments, and workspace the session id was created with. A later launch
    /// that does not match does not reuse the id.
    var acpLaunchFingerprint: String? = nil
    /// The earlier conversation a native session was handed (`ConversationHandoff`), which
    /// `read_conversation` reads by the handoff's numbers. Absent when no handoff happened.
    var conversationArchive: [HandoffTurn]? = nil
    /// Tokens per model id (main and helper models), for the usage view. Absent on older files, which
    /// attribute the session's total to the chat's model.
    var usageByModel: [String: TokenUsage]? = nil
    /// The chat's helper agents and their transcripts.
    var subagents: [IDEAgentPersistedSubagent]? = nil
    var recentRuns: [IDEAgentConversation.RecentRun]? = nil
    var jobs: [IDEAgentPersistedJob]? = nil
    var delegation: IDEAgentDelegation? = nil
}
