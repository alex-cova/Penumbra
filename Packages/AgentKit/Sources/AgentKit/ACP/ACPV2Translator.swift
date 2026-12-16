// swiftlint:disable file_length
import Foundation

/// An `ACPTransport` that lets the v1 `ACPClientSession` talk to an ACP v2 (Preview) agent
/// (P2.4, `docs/ACP_V2_EVALUATION.md`). The session keeps speaking v1; this wrapper asks the agent for protocol 2,
/// rewrites each frame in both directions, and **falls back to a plain pass-through when the agent answers 1**,
/// so an agent that is not ready for v2 behaves exactly as without it. Nothing here runs unless the host opts in
/// (`ACPClientSession(preferredProtocolVersion: 2)`), and the default path never constructs it.
///
/// What it changes, and what it cannot carry over (the host's file and terminal services do not exist in v2):
/// - `initialize`: v2 shape (`info`, `capabilities`), advertising nothing; the answer is mapped to v1's. An answer in
///   the old shape (Kiro echoes `protocolVersion: 2` that way) is treated as v1.
/// - `session/prompt` gets an `idempotencyKey` and its answer is only an acknowledgement, so the v1 response the session
///   waits for is built from the turn's `state_update` (`idle` and its `stopReason`).
/// - `session/load` becomes `session/resume` with `replayFrom`; `authenticate` becomes `auth/login`;
///   `session/set_mode` becomes `session/set_config_option` on the option of category `mode`.
/// - Updates: upserts become v1 chunks and `tool_call`/`tool_call_update`; diffs, being git patches, are shown as text;
///   terminals the agent owns are shown as their output so far (`ACPV2Updates`).
/// - `fs/*` and `terminal/*` requests are refused with `-32601`; `$/cancel_request` is dropped (Stop already answers
///   pending permission cards itself); JSON-RPC batches are refused with `-32600`.
public final class ACPV2Translator: ACPTransport, @unchecked Sendable {
// swiftlint:disable:previous type_body_length
    public enum Mode: Sendable, Equatable {
        /// `initialize` has not been answered yet.
        case negotiating
        /// The agent speaks v2: frames are translated.
        case v2
        /// The agent answered 1 (or in v1's shape): frames pass through.
        case v1
    }

    private enum Pending {
        case initialize, setup, prompt(String), configOption, setMode
    }

    private struct Turn {
        var id: JSONRPCID
        var acked = false
        var sawRunning = false
        var idle: ACPV2Updates.StateSignal?
    }

    private struct Routed {
        var toClient: [JSONRPCMessage] = []
        var toAgent: [JSONRPCMessage] = []
        var rawToClient: Data?
        var rawToAgent: Data?
    }

    public let incoming: AsyncStream<Data>
    private let inner: any ACPTransport
    private let requestedVersion: Int
    private let output: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var currentMode: Mode = .negotiating
    private var pending: [JSONRPCID: Pending] = [:]
    private var turns: [String: Turn] = [:]
    private var converter = ACPV2Updates()
    private var pump: Task<Void, Never>?

    private static let maximumLine = 16 * 1_024 * 1_024

    public init(wrapping transport: any ACPTransport, requestedVersion: Int = 2) {
        inner = transport
        self.requestedVersion = requestedVersion
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        incoming = stream
        output = continuation
        pump = Task { [weak self] in await self?.run() }
    }

    public var mode: Mode { lock.withLock { currentMode } }

    /// 2 once the agent answered in v2, 1 after a fallback, nil before `initialize` is answered.
    public var negotiatedProtocolVersion: Int? {
        switch mode {
        case .negotiating:
            nil
        case .v2:
            2
        case .v1:
            1
        }
    }

    public func close() async {
        pump?.cancel()
        await inner.close()
        output.finish()
    }

    // MARK: - Client to agent

    public func send(_ line: Data) async throws {
        let routed = lock.withLock { fromClient(line) }
        try await deliver(routed)
    }

    private func deliver(_ routed: Routed) async throws {
        if let raw = routed.rawToClient { output.yield(Self.framed(raw)) }
        for message in routed.toClient { output.yield(Self.framed(try message.serialized())) }
        if let raw = routed.rawToAgent { try await inner.send(raw) }
        for message in routed.toAgent { try await inner.send(try message.serialized()) }
    }

    private static func framed(_ data: Data) -> Data {
        data.last == UInt8(ascii: "\n") ? data : data + Data([UInt8(ascii: "\n")])
    }

    private func fromClient(_ line: Data) -> Routed {
        guard currentMode != .v1, let message = try? JSONRPCMessage(parsing: line),
              case let .request(id, method, params) = message else { return Routed(rawToAgent: line) }
        var routed = Routed()
        func forward(_ method: String, _ params: JSONValue?) {
            routed.toAgent = [.request(id: id, method: method, params: params)]
        }
        let session = params?.string("sessionId")
        switch method {
        case "initialize":
            pending[id] = .initialize
            forward(method, Self.initializeParams(from: params, version: requestedVersion))
        case "authenticate":
            // Unverified: the params of `auth/login` come from a summary of the Preview pages.
            forward("auth/login", params)
        case "session/new", "session/resume":
            pending[id] = .setup
            forward(method, Self.settingUp(params))
        case "session/load":
            pending[id] = .setup
            var replaced = Self.settingUp(params)
            replaced = Self.adding(["replayFrom": .object(["type": "start"])], to: replaced)
            forward("session/resume", replaced)
        case "session/prompt":
            if let session { turns[session] = Turn(id: id); pending[id] = .prompt(session) }
            forward(method, Self.adding(["idempotencyKey": .string(UUID().uuidString)], to: params))
        case "session/set_mode":
            routeSetMode(id: id, params: params, session: session, into: &routed)
        case "session/set_config_option":
            pending[id] = .configOption
            let isBoolean = params?["value"]?.boolValue != nil
            forward(method, Self.adding(["type": isBoolean ? "boolean" : "id"], to: params))
        default:
            forward(method, params)
        }
        return routed
    }

    private func routeSetMode(id: JSONRPCID, params: JSONValue?, session: String?, into routed: inout Routed) {
        guard let configID = converter.modeConfigID, let session, let value = params?.string("modeId") else {
            routed.toClient = [.error(id: id, error: .methodNotFound("session/set_mode"))]
            return
        }
        pending[id] = .setMode
        routed.toAgent = [.request(id: id, method: "session/set_config_option", params: .object([
            "sessionId": .string(session), "configId": .string(configID), "type": "id", "value": .string(value)
        ]))]
    }

    private static func initializeParams(from params: JSONValue?, version: Int) -> JSONValue {
        let info = params?["clientInfo"] ?? .object(["name": "AgentKit", "version": "1"])
        var capabilities: [String: JSONValue] = [:]
        // The only client capability v2 still has that v1's host can provide: asking the user a question.
        if params?["clientCapabilities"]?["elicitation"]?["form"] != nil { capabilities["elicitation"] = .object(["form": .object([:])]) }
        return .object(["protocolVersion": .int(version), "info": info, "capabilities": .object(capabilities)])
    }

    /// v2 wants `type` on every MCP server (v1 left it off for stdio).
    private static func settingUp(_ params: JSONValue?) -> JSONValue? {
        guard case .object(var object)? = params else {
            return params
        }
        if let servers = object["mcpServers"]?.arrayValue {
            object["mcpServers"] = .array(servers.map { server in
                guard case .object(var entry) = server, entry["type"] == nil, entry["command"] != nil else {
                    return server
                }
                entry["type"] = "stdio"
                return .object(entry)
            })
        }
        return .object(object)
    }

    private static func adding(_ extra: [String: JSONValue], to params: JSONValue?) -> JSONValue? {
        guard case .object(var object)? = params else {
            return params
        }
        for (key, value) in extra { object[key] = value }
        return .object(object)
    }

    // MARK: - Agent to client

    private func run() async {
        var buffer = Data()
        for await chunk in inner.incoming {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if !line.isEmpty { await handle(agentLine: line) }
            }
            if buffer.count > Self.maximumLine { buffer.removeAll() }
        }
        output.finish()
    }

    private func handle(agentLine line: Data) async {
        let routed = lock.withLock { fromAgent(line) }
        try? await deliver(routed)
    }

    private func fromAgent(_ line: Data) -> Routed {
        if currentMode == .v1 {
            return Routed(rawToClient: line)
        }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: line) else {
            return Routed(rawToClient: line)
        }
        if case .array = value {
            return Routed(toAgent: [.error(id: nil, error: JSONRPCError(code: -32_600, message: "Batches are not supported."))])
        }
        if value["method"] != nil, value["id"] == .null {
            return Routed(toAgent: [.error(id: nil, error: JSONRPCError(code: -32_600, message: "A request needs an id."))])
        }
        guard let message = try? JSONRPCMessage(parsing: line) else {
            return Routed(rawToClient: line)
        }
        switch message {
        case let .result(id, result):
            return answered(id: id, result: result, original: line)
        case let .error(id, error):
            return failed(id: id, error: error, original: line)
        case let .request(id, method, params):
            return requested(id: id, method: method, params: params, original: line)
        case let .notification(method, params):
            return notified(method: method, params: params, original: line)
        }
    }

    private func requested(id: JSONRPCID, method: String, params: JSONValue?, original: Data) -> Routed {
        if method.hasPrefix("fs/") || method.hasPrefix("terminal/") {
            // Removed in v2, and never advertised.
            return Routed(toAgent: [.error(id: id, error: .methodNotFound(method))])
        }
        guard method == "session/request_permission", let params else {
            return Routed(rawToClient: original)
        }
        return Routed(toClient: [.request(id: id, method: method, params: permission(params, id: id))])
    }

    /// v2 puts the tool call under `subject` and a required `title` beside it; v1 reads `toolCall`.
    private func permission(_ params: JSONValue, id: JSONRPCID) -> JSONValue {
        guard case .object(var object) = params else {
            return params
        }
        let title = params.string("title") ?? "Permission requested"
        let subject = params["subject"]
        var call: [String: JSONValue]
        switch subject?.string("type") {
        case "tool_call":
            call = subject?["toolCall"]?.objectValue ?? [:]
            if call["title"] == nil || call["title"] == .null { call["title"] = .string(title) }
            if let content = call["content"]?.arrayValue {
                call["content"] = .array(content.compactMap { item in
                    item.string("type") == "diff" ? Self.diffText(item) : item.string("type") == "terminal" ? nil : item
                })
            }
        case "command":
            call = [
                "toolCallId": subject?["toolCallId"].flatMap { $0 == .null ? nil : $0 } ?? .string("permission-\(Self.describe(id))"),
                "title": .string(title), "kind": "execute",
                "rawInput": .object(["command": subject?["command"] ?? "", "cwd": subject?["cwd"] ?? ""])
            ]
        default:
            call = ["toolCallId": .string("permission-\(Self.describe(id))"), "title": .string(title)]
        }
        if call["toolCallId"] == nil { call["toolCallId"] = .string("permission-\(Self.describe(id))") }
        object["toolCall"] = .object(call)
        object["subject"] = nil
        return .object(object)
    }

    private static func diffText(_ item: JSONValue) -> JSONValue {
        .object(["type": "content", "content": .object(["type": "text", "text": .string(ACPV2Updates.describeDiff(item))])])
    }

    private static func describe(_ id: JSONRPCID) -> String {
        switch id {
        case .int(let value):
            String(value)
        case .string(let value):
            value
        }
    }

    private func notified(method: String, params: JSONValue?, original: Data) -> Routed {
        switch method {
        case "$/cancel_request":
            return Routed()
        case "session/update":
            guard let session = params?.string("sessionId"), let update = params?["update"] else {
                return Routed(rawToClient: original)
            }
            let conversion = converter.convert(sessionId: session, update: update)
            var routed = Routed()
            if let signal = conversion.state { routed.toClient += turnSignal(session: session, signal) }
            routed.toClient += conversion.updates.map { update in
                .notification(method: method, params: .object(["sessionId": .string(session), "update": update]))
            }
            return routed
        default:
            return Routed(rawToClient: original)
        }
    }

    // MARK: - Turns

    /// The `session/prompt` answer is an acknowledgement; the turn is over when the session goes `idle`.
    private func turnSignal(session: String, _ signal: ACPV2Updates.StateSignal) -> [JSONRPCMessage] {
        guard var turn = turns[session] else {
            return []
        }
        switch signal.state {
        case "running", "requires_action":
            turn.sawRunning = true
            turn.idle = nil
        case "idle":
            turn.idle = signal
        default:
            break
        }
        turns[session] = turn
        return finishTurn(session)
    }

    /// A stale `idle` snapshot has no stop reason and no `running` before it; anything else ends the turn.
    private func finishTurn(_ session: String) -> [JSONRPCMessage] {
        guard let turn = turns[session], turn.acked, let idle = turn.idle,
              turn.sawRunning || idle.stopReason != nil else { return [] }
        turns[session] = nil
        if idle.stopReason == "error", let error = idle.error {
            return [.error(id: turn.id, error: error)]
        }
        return [.result(id: turn.id, result: .object(["stopReason": .string(idle.stopReason ?? "end_turn")]))]
    }

    // MARK: - Responses

    private func answered(id: JSONRPCID, result: JSONValue, original: Data) -> Routed {
        guard let kind = pending.removeValue(forKey: id) else {
            return Routed(rawToClient: original)
        }
        switch kind {
        case .initialize:
            let (translated, mode) = Self.translateInitialize(result)
            currentMode = mode
            return Routed(toClient: [.result(id: id, result: translated)])
        case .setup:
            return Routed(toClient: [.result(id: id, result: setUp(result))])
        case .configOption:
            guard case .object(var object) = result, let options = object["configOptions"] else {
                return Routed(toClient: [.result(id: id, result: result)])
            }
            let converted = ACPV2Updates.configOptions(options)
            _ = converter.modes(from: converted)
            object["configOptions"] = converted
            return Routed(toClient: [.result(id: id, result: .object(object))])
        case .setMode:
            if let options = result["configOptions"] { _ = converter.modes(from: ACPV2Updates.configOptions(options)) }
            return Routed(toClient: [.result(id: id, result: .object([:]))])
        case .prompt(let session):
            turns[session]?.acked = true
            return Routed(toClient: finishTurn(session))
        }
    }

    private func failed(id: JSONRPCID?, error: JSONRPCError, original: Data) -> Routed {
        guard let id, let kind = pending.removeValue(forKey: id) else {
            return Routed(rawToClient: original)
        }
        if case .prompt(let session) = kind {
            turns[session] = nil
            // Cancelled before the message was inserted: v1 ends such a turn with `cancelled`.
            if error.code == -32_800 {
                return Routed(toClient: [.result(id: id, result: .object(["stopReason": "cancelled"]))])
            }
        }
        return Routed(rawToClient: original)
    }

    private func setUp(_ result: JSONValue) -> JSONValue {
        guard case .object(var object) = result else {
            return result
        }
        if let options = object["configOptions"] {
            let converted = ACPV2Updates.configOptions(options)
            object["configOptions"] = converted
            if let modes = converter.modes(from: converted) { object["modes"] = modes }
        }
        return .object(object)
    }

    /// v2's `initialize` result as v1's, and which version the agent really speaks. v2 has `info` and
    /// `capabilities`; an answer with `agentCapabilities` is v1's shape whatever number it carries.
    static func translateInitialize(_ result: JSONValue) -> (JSONValue, Mode) {
        guard result["info"] != nil, result["capabilities"] != nil, result["agentCapabilities"] == nil,
              case .object(let object) = result else {
            guard case .object(var old) = result else {
                return (result, .v1)
            }
            if old["protocolVersion"] != nil { old["protocolVersion"] = .int(1) }
            return (.object(old), .v1)
        }
        var translated: [String: JSONValue] = [
            "protocolVersion": .int(acpProtocolVersion),
            "agentCapabilities": v1Capabilities(object["capabilities"]),
            "authMethods": .array((object["authMethods"]?.arrayValue ?? []).map(authMethod))
        ]
        if let info = object["info"] { translated["agentInfo"] = info }
        return (.object(translated), .v2)
    }

    private static func authMethod(_ method: JSONValue) -> JSONValue {
        guard case .object(var object) = method else {
            return method
        }
        if let id = object.removeValue(forKey: "methodId") { object["id"] = id }
        return .object(object)
    }

    /// `capabilities.session` present means the baseline session methods exist; its keys say which extras do.
    private static func v1Capabilities(_ capabilities: JSONValue?) -> JSONValue {
        guard let session = capabilities?["session"], session != .null else {
            return .object([:])
        }
        func has(_ value: JSONValue?, _ key: String) -> Bool { value?[key].map { $0 != .null } ?? false }
        var sessionCapabilities: [String: JSONValue] = ["list": .object([:]), "resume": .object([:]), "close": .object([:])]
        for key in ["delete", "fork", "additionalDirectories"] where has(session, key) { sessionCapabilities[key] = .object([:]) }
        let prompt = session["prompt"]
        let mcp = session["mcp"]
        return .object([
            "loadSession": true,
            "promptCapabilities": .object([
                "image": .bool(has(prompt, "image")), "audio": .bool(has(prompt, "audio")),
                "embeddedContext": .bool(has(prompt, "embeddedContext"))
            ]),
            "mcpCapabilities": .object(["http": .bool(has(mcp, "http")), "sse": false]),
            "sessionCapabilities": .object(sessionCapabilities)
        ])
    }
}
