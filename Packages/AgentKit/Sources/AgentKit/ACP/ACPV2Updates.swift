import Foundation

/// ACP v2 (Preview) `session/update` payloads rewritten as the v1 updates `ACPSessionUpdate` already models
/// (`docs/ACP_V2_EVALUATION.md`). Pure and stateful: v2 messages, tool calls and terminals are upserts keyed by id, so
/// turning them into v1's append-only chunks and `tool_call`/`tool_call_update` pairs needs what was seen before.
/// Field names marked "unverified" come from summaries of the Preview pages, not from a live agent.
struct ACPV2Updates {
    /// What a `state_update` said, for the transport's prompt bookkeeping. It never reaches the session.
    struct StateSignal: Equatable {
        var state: String
        var stopReason: String?
        var error: JSONRPCError?
    }

    struct Conversion {
        var updates: [JSONValue] = []
        var state: StateSignal?
    }

    private struct ToolCall {
        var rawContent: [JSONValue] = []
    }

    /// Output kept per terminal (the last `maximumTerminalBytes`), and whether it exited.
    private struct Terminal {
        var output = Data()
        var exit: String?
    }

    static let maximumTerminalBytes = 64 * 1024

    private var messages: [String: String] = [:]
    private var toolCalls: [String: ToolCall] = [:]
    private var terminals: [String: Terminal] = [:]
    private var terminalCalls: [String: Set<String>] = [:]
    private(set) var modeConfigID: String?
    private var modeValue: String?

    private static func key(_ session: String, _ id: String) -> String { session + "\u{1F}" + id }

    // MARK: - Entry point

    mutating func convert(sessionId: String, update: JSONValue) -> Conversion {
        let type = update.string("sessionUpdate") ?? ""
        var result = Conversion()
        switch type {
        case "state_update":
            // A message is whole by the time its turn ends; what was kept to tell new text from old is not needed
            // again, and an agent that reuses an id next turn must not be taken for a repeat.
            if update.string("state") == "idle" { messages.removeAll() }
            result.state = StateSignal(
                state: update.string("state") ?? "unknown", stopReason: update.string("stopReason"),
                error: update["error"].flatMap(JSONRPCError.init(jsonValue:)))
        case "user_message", "agent_message", "agent_thought":
            result.updates = whole(type: type, session: sessionId, update: update)
        case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
            result.updates = chunk(type: type, session: sessionId, update: update)
        case "tool_call_update":
            result.updates = toolCall(session: sessionId, update: update, appended: nil)
        case "tool_call_content_chunk":
            guard let id = update.string("toolCallId"), let item = update["content"] else { break }
            result.updates = toolCall(session: sessionId, update: .object(["toolCallId": .string(id)]), appended: item)
        case "terminal_update":
            result.updates = terminalUpdate(session: sessionId, update: update)
        case "terminal_output_chunk":
            result.updates = terminalChunk(session: sessionId, update: update)
        case "plan_update":
            // Unverified: the items array may be called `entries` or `items`.
            let plan = update["plan"]
            let entries = (plan?["entries"] ?? plan?["items"])?.arrayValue ?? []
            if plan?.string("type") != "markdown" {
                result.updates = [.object(["sessionUpdate": "plan", "entries": .array(entries.map(Self.planEntry))])]
            }
        case "plan_removed":
            result.updates = [.object(["sessionUpdate": "plan", "entries": .array([])])]
        case "config_option_update":
            let options = Self.configOptions(update["configOptions"])
            result.updates = [.object(["sessionUpdate": "config_option_update", "configOptions": options])]
            let before = modeValue
            if modes(from: options) != nil, let now = modeValue, now != before {
                result.updates.append(.object(["sessionUpdate": "current_mode_update", "currentModeId": .string(now)]))
            }
        case "replay_complete", "":
            break
        default:
            // subagent_update, session_message*, usage_update, session_info_update, available_commands_update, notices:
            // the same name and shape in v1 (a v1 client ignores what it does not know).
            result.updates = [update]
        }
        return result
    }

    // MARK: - Messages

    private mutating func whole(type: String, session: String, update: JSONValue) -> [JSONValue] {
        guard let id = update.string("messageId") else { return [] }
        let name = Self.chunkName(type), key = Self.key(session, type + ":" + id)
        let blocks = update["content"]?.arrayValue ?? []
        let text = blocks.compactMap { $0.string("type") == "text" ? $0.string("text") : nil }.joined()
        let known = messages[key] ?? ""
        messages[key] = text
        if blocks.isEmpty { return [] }
        if known.isEmpty {
            return blocks.map { .object(["sessionUpdate": .string(name), "content": $0]) }
        }
        // v1 only appends: an upsert that extends what was shown sends the new tail, any other rewrite is dropped.
        guard text.hasPrefix(known), text.count > known.count else { return [] }
        return [Self.textChunk(name, String(text.dropFirst(known.count)))]
    }

    private mutating func chunk(type: String, session: String, update: JSONValue) -> [JSONValue] {
        if let id = update.string("messageId"), let text = update["content"]?.string("text") {
            messages[Self.key(session, Self.wholeName(type) + ":" + id), default: ""] += text
        }
        guard let content = update["content"] else { return [] }
        return [.object(["sessionUpdate": .string(type), "content": content])]
    }

    private static func chunkName(_ whole: String) -> String { whole == "agent_thought" ? "agent_thought_chunk" : whole + "_chunk" }
    private static func wholeName(_ chunk: String) -> String { chunk == "agent_thought_chunk" ? "agent_thought" : String(chunk.dropLast("_chunk".count)) }
    private static func textChunk(_ name: String, _ text: String) -> JSONValue {
        .object(["sessionUpdate": .string(name), "content": .object(["type": "text", "text": .string(text)])])
    }

    // MARK: - Tool calls

    private mutating func toolCall(session: String, update: JSONValue, appended: JSONValue?) -> [JSONValue] {
        guard let id = update.string("toolCallId") else { return [] }
        let key = Self.key(session, id)
        let isNew = toolCalls[key] == nil
        var call = toolCalls[key] ?? ToolCall()
        var contentChanged = isNew
        if let content = update["content"] {
            call.rawContent = content.arrayValue ?? []
            contentChanged = true
        }
        if let appended { call.rawContent.append(appended); contentChanged = true }
        toolCalls[key] = call

        var out: [String: JSONValue] = [
            "sessionUpdate": .string(isNew ? "tool_call" : "tool_call_update"), "toolCallId": .string(id),
        ]
        // `null` clears a field in v2; v1 reads an absent field as unchanged, which is the closest it has.
        for field in ["title", "name", "kind", "rawInput", "rawOutput"] {
            if let value = update[field], value != .null { out[field] = value }
        }
        if let status = update.string("status") { out["status"] = .string(Self.status(status)) }
        else if isNew { out["status"] = "pending" }
        if let locations = update["locations"]?.arrayValue { out["locations"] = .array(locations) }
        if contentChanged { out["content"] = .array(render(call.rawContent, owner: key)) }
        return [.object(out)]
    }

    /// v1 has no `paused` or `cancelled`: a paused call is still running, a cancelled one ended without a result.
    private static func status(_ raw: String) -> String {
        switch raw {
        case "paused": "in_progress"
        case "cancelled": "failed"
        default: raw
        }
    }

    /// v2 content items as v1's. A diff is a git patch, not old and new text, so it is shown as the patch; a terminal is
    /// the agent's own and is shown as the output seen so far, since the host does not own it.
    private mutating func render(_ items: [JSONValue], owner: String) -> [JSONValue] {
        items.compactMap { item in
            switch item.string("type") {
            case "diff": Self.text(Self.describeDiff(item))
            case "terminal":
                item.string("terminalId").map { id in
                    let session = owner.split(separator: "\u{1F}", maxSplits: 1).first.map(String.init) ?? ""
                    terminalCalls[Self.key(session, id), default: []].insert(owner)
                    return Self.text(Self.terminalText(terminals[Self.key(session, id)]))
                }
            default: item
            }
        }
    }

    private static func text(_ string: String) -> JSONValue {
        .object(["type": "content", "content": .object(["type": "text", "text": .string(string)])])
    }

    static func describeDiff(_ item: JSONValue) -> String {
        let changes = item["changes"]?.arrayValue ?? []
        let heading = changes.map { change -> String in
            let operation = change.string("operation") ?? "modify"
            let path = change.string("path") ?? "?"
            if let old = change.string("oldPath") { return "\(operation) \(old) → \(path)" }
            return "\(operation) \(path)"
        }.joined(separator: "\n")
        guard let patch = item["patch"], patch.string("format") == "git_patch", let body = patch.string("text") else { return heading }
        return heading.isEmpty ? body : heading + "\n" + body
    }

    private static func terminalText(_ terminal: Terminal?) -> String {
        guard let terminal else { return "" }
        var text = String(decoding: terminal.output, as: UTF8.self)
        if let exit = terminal.exit { text += (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + "[\(exit)]" }
        return text
    }

    // MARK: - Terminals

    private mutating func terminalUpdate(session: String, update: JSONValue) -> [JSONValue] {
        guard let id = update.string("terminalId") else { return [] }
        let key = Self.key(session, id)
        var terminal = terminals[key] ?? Terminal()
        if let data = update["output"]?.string("data"), let bytes = Data(base64Encoded: data) {
            terminal.output = Data(bytes.suffix(Self.maximumTerminalBytes))
        }
        if let status = update["exitStatus"], status != .null {
            if let code = status["exitCode"]?.intValue { terminal.exit = "exit code \(code)" }
            else if let signal = status.string("signal") { terminal.exit = "stopped by \(signal)" }
            else { terminal.exit = "exited" }
        }
        terminals[key] = terminal
        return refresh(terminalKey: key)
    }

    private mutating func terminalChunk(session: String, update: JSONValue) -> [JSONValue] {
        guard let id = update.string("terminalId"), let data = update.string("data"),
              let bytes = Data(base64Encoded: data) else { return [] }
        let key = Self.key(session, id)
        var terminal = terminals[key] ?? Terminal()
        terminal.output = Data((terminal.output + bytes).suffix(Self.maximumTerminalBytes))
        terminals[key] = terminal
        return refresh(terminalKey: key)
    }

    /// The tool calls that show this terminal get its output again.
    private mutating func refresh(terminalKey: String) -> [JSONValue] {
        var out: [JSONValue] = []
        for owner in (terminalCalls[terminalKey] ?? []).sorted() {
            guard let call = toolCalls[owner] else { continue }
            let id = owner.split(separator: "\u{1F}", maxSplits: 1).last.map(String.init) ?? ""
            out.append(.object([
                "sessionUpdate": "tool_call_update", "toolCallId": .string(id),
                "content": .array(render(call.rawContent, owner: owner)),
            ]))
        }
        return out
    }

    // MARK: - Plans

    private static func planEntry(_ item: JSONValue) -> JSONValue {
        let status = item.string("status") == "cancelled" ? "completed" : item.string("status") ?? "pending"
        return .object([
            "content": item["content"] ?? "", "priority": .string(item.string("priority") ?? "medium"), "status": .string(status),
        ])
    }

    // MARK: - Configuration options and modes

    /// v2 names the id `configId` and a group `groupId`; v1 calls them `id` and `group`.
    static func configOptions(_ value: JSONValue?) -> JSONValue {
        .array((value?.arrayValue ?? []).map(configOption))
    }

    private static func configOption(_ option: JSONValue) -> JSONValue {
        guard case .object(var object) = option else { return option }
        if let id = object.removeValue(forKey: "configId") { object["id"] = id }
        if let options = object["options"]?.arrayValue {
            object["options"] = .array(options.map { entry in
                guard case .object(var inner) = entry, let group = inner.removeValue(forKey: "groupId") else { return entry }
                inner["group"] = group
                if let nested = inner["options"]?.arrayValue { inner["options"] = .array(nested) }
                return .object(inner)
            })
        }
        return .object(object)
    }

    /// v2 has no `modes`; an option of category `mode` is the same control. Returns the v1 `modes` object.
    mutating func modes(from options: JSONValue) -> JSONValue? {
        guard let option = options.arrayValue?.first(where: { $0.string("category") == "mode" && $0.string("type") != "boolean" }),
              let current = option.string("currentValue") else { return nil }
        modeConfigID = option.string("id")
        modeValue = current
        var available: [JSONValue] = []
        func collect(_ entries: [JSONValue]) {
            for entry in entries {
                if let nested = entry["options"]?.arrayValue { collect(nested); continue }
                guard let value = entry.string("value") else { continue }
                var mode: [String: JSONValue] = ["id": .string(value), "name": .string(entry.string("name") ?? value)]
                if let description = entry.string("description") { mode["description"] = .string(description) }
                available.append(.object(mode))
            }
        }
        collect(option["options"]?.arrayValue ?? [])
        return .object(["currentModeId": .string(current), "availableModes": .array(available)])
    }
}
