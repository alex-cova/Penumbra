// swiftlint:disable file_length
@testable import AgentKit
import Foundation
import Testing

/// A scripted ACP v2 (Preview) agent. It answers in v2's shapes and records every request and notification it gets.
final class FakeACPV2Agent: @unchecked Sendable {
    let connection: ACPConnection
    let requests = ACPLocked<[(method: String, params: JSONValue?)]>([])
    let notifications = ACPLocked<[String]>([])
    /// Runs after `session/prompt` has been acknowledged, like an agent working on the turn.
    var onTurn: @Sendable (FakeACPV2Agent, JSONValue?) async -> Void = { agent, _ in
        await agent.state("running")
        await agent.message("agent_message", "Done.")
        await agent.state("idle", stopReason: "end_turn")
    }
    /// Runs inside `session/resume` before the answer, like replayed history.
    var onResume: @Sendable (FakeACPV2Agent) async -> Void = { _ in }
    var promptError: JSONRPCError?
    var initializeResult: JSONValue
    let sessionID = "s1"

    static let modeOption: JSONValue = .object([
        "configId": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "default",
        "options": .array([
            .object(["value": "default", "name": "Default"]),
            .object(["value": "plan", "name": "Plan", "description": "Read only"])
        ])
    ])

    init(transport: ACPInMemoryTransport, initialize: JSONValue? = nil) async {
        connection = ACPConnection(transport: transport)
        if let initialize {
            initializeResult = initialize
        } else {
            initializeResult = (try? JSONValue(parsing: """
            {"protocolVersion":2,"info":{"name":"FakeV2","version":"1"},"authMethods":[{"methodId":"key","name":"Key","type":"agent"}],
             "capabilities":{"session":{"prompt":{"image":{}},"mcp":{"stdio":{},"http":{}},"delete":{}}}}
            """)) ?? .object([:])
        }
        await connection.setRequestHandler { [self] method, params in await handle(method, params) }
        await connection.setNotificationHandler { [self] method, _ in notifications.mutate { $0.append(method) } }
        await connection.start()
    }

    func handle(_ method: String, _ params: JSONValue?) async -> Result<JSONValue, JSONRPCError> {
        requests.mutate { $0.append((method, params)) }
        switch method {
        case "initialize":
            return .success(initializeResult)
        case "session/new":
            return .success(.object(["sessionId": .string(sessionID), "configOptions": .array([Self.modeOption])]))
        case "session/resume":
            await onResume(self)
            return .success(.object(["configOptions": .array([Self.modeOption])]))
        case "session/prompt":
            if let promptError {
                return .failure(promptError)
            }
            Task { [self] in
                try? await Task.sleep(for: .milliseconds(20))
                await onTurn(self, params)
            }
            return .success(.object(["messageId": "m-user"]))
        case "session/set_config_option":
            return .success(.object(["configOptions": .array([Self.modeOption])]))
        case "auth/login", "session/close":
            return .success(.object([:]))
        default:
            return .failure(.methodNotFound(method))
        }
    }

    func update(_ update: JSONValue, session: String? = nil) async {
        try? await connection.notify(method: "session/update", params: .object([
            "sessionId": .string(session ?? sessionID), "update": update
        ]))
    }

    func state(_ state: String, stopReason: String? = nil, error: JSONValue? = nil) async {
        var update: [String: JSONValue] = ["sessionUpdate": "state_update", "state": .string(state)]
        if let stopReason { update["stopReason"] = .string(stopReason) }
        if let error { update["error"] = error }
        await self.update(.object(update))
    }

    func message(_ kind: String, _ text: String, id: String = "m-agent") async {
        await update(.object([
            "sessionUpdate": .string(kind), "messageId": .string(id),
            "content": .array([.object(["type": "text", "text": .string(text)])])
        ]))
    }

    func tool(_ id: String, _ fields: [String: JSONValue] = [:]) async {
        var update = fields
        update["sessionUpdate"] = "tool_call_update"
        update["toolCallId"] = .string(id)
        await self.update(.object(update))
    }

    func permission(toolCallId: String) async -> JSONValue? {
        try? await connection.request(method: "session/request_permission", params: .object([
            "sessionId": .string(sessionID), "title": "Run git status",
            "subject": .object(["type": "command", "command": "git status", "cwd": "/tmp/project", "toolCallId": .string(toolCallId)]),
            "options": .array([
                .object(["optionId": "allow", "name": "Allow", "kind": "allow_once"]),
                .object(["optionId": "reject", "name": "Reject", "kind": "reject_once"])
            ])
        ]))
    }

    func sentMethods() -> [String] { requests.get().map(\.method) }
    func params(of method: String) -> JSONValue? { requests.get().last { $0.method == method }?.params }
}

@Suite struct ACPV2Tests {
// swiftlint:disable:previous type_body_length
    private func make(
        _ configure: (FakeACPV2Agent) -> Void = { _ in }, initialize: JSONValue? = nil, version: Int = 2
    ) async -> (ACPClientSession, FakeACPV2Agent) {
        let (client, peer) = acpPair()
        let agent = await FakeACPV2Agent(transport: peer, initialize: initialize)
        configure(agent)
        let session = ACPClientSession(transport: client, cwd: "/tmp/project", preferredProtocolVersion: version)
        return (session, agent)
    }

    private func drive(_ session: ACPClientSession, _ text: String = "go", allow: String? = "allow") async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await event in await session.send(text) {
            events.append(event)
            if case .approvalRequested(let request) = event, let allow {
                await session.resolvePermission(callID: request.callID, optionId: allow)
            }
        }
        return events
    }

    private func text(_ events: [AgentEvent]) -> String {
        events.compactMap { if case .textDelta(let text) = $0 { text } else { nil } }.joined()
    }

    // MARK: Negotiation

    @Test func theSessionAsksForV2InV2sShapeAndAdvertisesNothing() async throws {
        let (session, agent) = await make()
        let response = try await session.connect()
        let params = try #require(agent.params(of: "initialize"))
        #expect(params["protocolVersion"] == .int(2))
        #expect(params["info"]?.string("name") == "Umbra")
        #expect(params["capabilities"] == .object([:]))
        #expect(params["clientInfo"] == nil && params["clientCapabilities"] == nil)
        // The session sees v1: a version it accepts, the agent's name and capabilities in v1's names.
        #expect(response.protocolVersion == 1)
        #expect(response.agentInfo?.name == "FakeV2")
        #expect(response.agentCapabilities.loadSession && response.agentCapabilities.supportsList)
        #expect(response.agentCapabilities.supportsDelete && !response.agentCapabilities.advertisesFork)
        #expect(response.agentCapabilities.promptCapabilities.image && !response.agentCapabilities.promptCapabilities.audio)
        #expect(response.authMethods.first?.id == "key")
        #expect(session.negotiatedProtocolVersion == 2)
        await session.close()
    }

    /// The real adapters' answers (captured 2026-12-15) map to what v1's session reads.
    @Test(arguments: ["v2-initialize-claude-code.json", "v2-initialize-codex.json"])
    func aRealAdaptersAnswerBecomesV1sShape(name: String) throws {
        let raw = try JSONValue(parsing: fixtureText("ACP/\(name)"))
        let (translated, mode) = ACPV2Translator.translateInitialize(raw)
        #expect(mode == .v2)
        let response = try ACPInitializeResponse(jsonValue: translated)
        #expect(response.protocolVersion == acpProtocolVersion)
        #expect(response.agentInfo?.name.hasPrefix("@agentclientprotocol/") == true)
        let capabilities = response.agentCapabilities
        #expect(capabilities.loadSession && capabilities.supportsList && capabilities.supportsResume && capabilities.supportsClose)
        #expect(capabilities.supportsDelete && capabilities.advertisesFork)
        #expect(capabilities.promptCapabilities.image && capabilities.promptCapabilities.embeddedContext && !capabilities.promptCapabilities.audio)
        #expect(capabilities.mcpCapabilities?.bool("http") == true)
        if name.contains("codex") { #expect(response.authMethods.map(\.id) == ["api-key", "chat-gpt"]) }
    }

    @Test func aDefaultSessionNeverUsesTheTranslator() async throws {
        let (client, _) = acpPair()
        let session = ACPClientSession(transport: client, cwd: "/tmp/project")
        #expect(session.negotiatedProtocolVersion == 1)
    }

    @Test func aV1AgentAnswersOneAndIsServedAsV1() async throws {
        let (client, peer) = acpPair()
        let fake = await FakeACPAgent.make(transport: peer)
        let session = ACPClientSession(transport: client, cwd: "/tmp/project", preferredProtocolVersion: 2)
        fake.protocolVersion = 1
        fake.onPrompt = { agent, _ in await agent.emitText("v1 works"); return "end_turn" }
        let events = await drive(session)
        #expect(session.negotiatedProtocolVersion == 1)
        #expect(text(events) == "v1 works")
        #expect(events.last == .runEnded(.completed))
        // The request it got was v2-shaped; everything after it is v1.
        #expect(fake.lastInitializeParams.get()?["protocolVersion"] == .int(2))
        #expect(fake.promptText.get() == "go")
    }

    @Test func anAgentThatEchoesTwoInV1sShapeIsServedAsV1() async throws {
        let (client, peer) = acpPair()
        let fake = await FakeACPAgent.make(transport: peer)
        fake.protocolVersion = 2   // answers in v1's shape with the number 2, as Kiro does
        let session = ACPClientSession(transport: client, cwd: "/tmp/project", preferredProtocolVersion: 2)
        let response = try await session.connect()
        #expect(response.protocolVersion == 1)
        #expect(session.negotiatedProtocolVersion == 1)
        await session.close()
    }

    @Test func anAgentThatRejectsEveryVersionFailsTheConnection() async throws {
        let (client, peer) = acpPair()
        let connection = ACPConnection(transport: peer)
        await connection.setRequestHandler { _, _ in
            .failure(JSONRPCError(code: -32_022, message: "Unsupported", data: .object(["requested": 2, "supported": .array([3])])))
        }
        await connection.start()
        let session = ACPClientSession(transport: client, cwd: "/tmp/project", preferredProtocolVersion: 2)
        await #expect(throws: ACPError.self) { try await session.connect() }
        _ = connection
    }

    // MARK: The turn

    @Test func aPromptCarriesAKeyAndTheTurnEndsOnIdleNotOnTheAcknowledgement() async throws {
        let gate = ACPLocked(false)
        let (session, agent) = await make { agent in
            agent.onTurn = { agent, _ in
                await agent.state("running")
                await agent.message("agent_message", "Working")
                while !gate.get() { try? await Task.sleep(for: .milliseconds(5)) }
                await agent.state("idle", stopReason: "end_turn")
            }
        }
        let seen = ACPLocked<[AgentEvent]>([])
        let consumer = Task {
            for await event in await session.send("do it") { seen.mutate { $0.append(event) } }
        }
        // The text comes after the acknowledgement; from then on the run is still going.
        try await eventually("the turn's text never arrived") { text(seen.get()) == "Working" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!seen.get().contains { if case .runEnded = $0 { true } else { false } })
        gate.set(true)
        await consumer.value
        #expect(seen.get().last == .runEnded(.completed))
        let key = agent.params(of: "session/prompt")?.string("idempotencyKey")
        #expect(key?.isEmpty == false)
        await session.close()
    }

    @Test func eachPromptGetsItsOwnKey() async throws {
        let (session, agent) = await make()
        _ = await drive(session, "one")
        _ = await drive(session, "two")
        let keys = agent.requests.get().filter { $0.method == "session/prompt" }.compactMap { $0.params?.string("idempotencyKey") }
        #expect(keys.count == 2 && Set(keys).count == 2)
        await session.close()
    }

    @Test func anErrorTurnFailsTheRunWithTheAgentsMessage() async throws {
        let (session, _) = await make { agent in
            agent.onTurn = { agent, _ in
                await agent.state("running")
                await agent.state("idle", stopReason: "error", error: .object(["code": -32_000, "message": "Authentication required"]))
            }
        }
        let events = await drive(session)
        #expect(events.last == .runEnded(.failed("Authentication required")))
        await session.close()
    }

    @Test func aPromptRefusedBeforeInsertionFailsTheRun() async throws {
        let (session, _) = await make { $0.promptError = JSONRPCError(code: -32_602, message: "Prompt must not be empty") }
        let events = await drive(session)
        #expect(events.last == .runEnded(.failed("Prompt must not be empty")))
        await session.close()
    }

    @Test func aPromptCancelledBeforeInsertionEndsTheRunAsStopped() async throws {
        let (session, _) = await make { $0.promptError = JSONRPCError(code: -32_800, message: "Cancelled") }
        let events = await drive(session)
        #expect(events.last == .runEnded(.stopped))
        await session.close()
    }

    @Test func aStaleIdleSnapshotDoesNotEndTheTurn() async throws {
        let (session, _) = await make { agent in
            agent.onTurn = { agent, _ in
                await agent.state("idle")           // a snapshot from before this turn: no stop reason, nothing ran
                await agent.state("running")
                await agent.message("agent_message", "real answer")
                await agent.state("idle", stopReason: "end_turn")
            }
        }
        let events = await drive(session)
        #expect(text(events) == "real answer")
        #expect(events.last == .runEnded(.completed))
        await session.close()
    }

    @Test func aTurnThatFinishesBeforeTheAcknowledgementStillEnds() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPV2Agent(transport: peer)
        await agent.connection.setRequestHandler { method, params in
            if method == "session/prompt" {
                // running and idle arrive before the acknowledgement.
                await agent.state("running")
                await agent.message("agent_message", "fast")
                await agent.state("idle", stopReason: "end_turn")
                return .success(.object(["messageId": "m1"]))
            }
            return await agent.handle(method, params)
        }
        let session = ACPClientSession(transport: client, cwd: "/tmp/project", preferredProtocolVersion: 2)
        let events = await drive(session)
        #expect(text(events) == "fast")
        #expect(events.last == .runEnded(.completed))
        await session.close()
    }

    // MARK: Updates

    @Test func upsertsBecomeOneStreamOfTextAndToolCallsCreateThemselves() async throws {
        let (session, _) = await make { agent in
            agent.onTurn = { agent, _ in
                await agent.state("running")
                await agent.message("agent_message", "Hel")
                await agent.message("agent_message", "Hello")
                await agent.message("agent_thought", "thinking", id: "t1")
                await agent.tool("call_1", ["title": "Read file", "name": "read_file", "kind": "read", "status": "in_progress"])
                await agent.tool("call_1", ["status": "completed", "rawOutput": "contents"])
                await agent.state("idle", stopReason: "end_turn")
            }
        }
        let events = await drive(session)
        #expect(text(events) == "Hello")
        #expect(events.contains { if case .reasoningDelta("thinking") = $0 { true } else { false } })
        #expect(events.contains { if case .toolCallStarted("call_1", "read_file") = $0 { true } else { false } })
        #expect(events.contains { if case .toolCallFinished("call_1", _, let output) = $0 { !output.isError } else { false } })
        await session.close()
    }

    @Test func aPermissionRequestInV2ShapeReachesTheHostAndTheAnswerGoesBack() async throws {
        let answer = ACPLocked<JSONValue?>(nil)
        let (session, _) = await make { agent in
            agent.onTurn = { agent, _ in
                await agent.state("running")
                await agent.tool("call_9", ["title": "git status", "kind": "execute", "status": "pending"])
                await agent.state("requires_action")
                answer.set(await agent.permission(toolCallId: "call_9"))
                await agent.state("running")
                await agent.tool("call_9", ["status": "completed", "rawOutput": "clean"])
                await agent.state("idle", stopReason: "end_turn")
            }
        }
        let events = await drive(session, allow: "allow")
        #expect(events.contains { if case .approvalRequested = $0 { true } else { false } })
        #expect(answer.get()?["outcome"]?.string("optionId") == "allow")
        #expect(events.last == .runEnded(.completed))
        await session.close()
    }

    @Test func fileAndTerminalRequestsAreRefusedBecauseV2RemovedThem() async throws {
        let refusals = ACPLocked<[Int]>([])
        let (session, _) = await make { agent in
            agent.onTurn = { agent, _ in
                await agent.state("running")
                for method in ["fs/read_text_file", "fs/write_text_file", "terminal/create"] {
                    do {
                        _ = try await agent.connection.request(
                            method: method, params: .object(["sessionId": "s1", "path": "/tmp/x"]))
                    } catch let ACPError.agentError(error) {
                        refusals.mutate { $0.append(error.code) }
                    } catch {}
                }
                await agent.state("idle", stopReason: "end_turn")
            }
        }
        _ = await drive(session)
        #expect(refusals.get() == [-32_601, -32_601, -32_601])
        await session.close()
    }

    @Test func aBatchFromTheAgentIsRefused() async throws {
        let (client, peer) = acpPair()
        let agentSide = ACPLocked<[Data]>([])
        let session = ACPClientSession(transport: client, cwd: "/tmp/project", preferredProtocolVersion: 2)
        let reader = Task { for await data in peer.incoming { agentSide.mutate { $0.append(data) } } }
        _ = Task { try? await session.connect() }
        try await eventually("the client never asked to initialize") { !agentSide.get().isEmpty }
        peer.sendRaw(Data(#"[{"jsonrpc":"2.0","method":"session/update"}]"#.utf8 + [10]))
        try await eventually("the batch was not answered with an invalid-request error") {
            agentSide.get().map { String(bytes: $0, encoding: .utf8) ?? "" }.joined().contains("-32600")
        }
        reader.cancel()
        await session.close()
    }

    // MARK: Sessions

    @Test func aSessionIsCreatedWithItsModeAsAConfigOptionAndModesAreStillSynthesized() async throws {
        let (session, agent) = await make()
        let id = try await session.newSession()
        #expect(id == "s1")
        let modes = await session.modeState
        #expect(modes?.currentModeId == "default")
        #expect(modes?.availableModes.map(\.id) == ["default", "plan"])
        #expect(await session.configOptions.first?.id == "mode")
        try await session.setAgentMode("plan")
        let set = try #require(agent.params(of: "session/set_config_option"))
        #expect(set.string("configId") == "mode" && set.string("type") == "id" && set.string("value") == "plan")
        #expect(!agent.sentMethods().contains("session/set_mode"))
        await session.close()
    }

    @Test func loadingASessionResumesItWithReplayAndHidesTheHistory() async throws {
        let (session, agent) = await make { agent in
            agent.onResume = { agent in
                await agent.message("user_message", "earlier question", id: "u0")
                await agent.message("agent_message", "earlier answer", id: "a0")
                await agent.update(.object(["sessionUpdate": "replay_complete"]))
                await agent.state("idle")
            }
        }
        let id = try await session.loadSession(id: "s1")
        #expect(id == "s1")
        #expect(!agent.sentMethods().contains("session/load"))
        let resume = try #require(agent.params(of: "session/resume"))
        #expect(resume["replayFrom"] == .object(["type": "start"]))
        #expect(resume.string("cwd") == "/tmp/project")
        // The next turn starts clean: history did not leak into it.
        let events = await drive(session)
        #expect(text(events) == "Done.")
        await session.close()
    }

    @Test func authenticationUsesAuthLogin() async throws {
        let (session, agent) = await make()
        try await session.connect()
        try await session.authenticate(methodId: "key")
        #expect(agent.params(of: "auth/login")?.string("methodId") == "key")
        #expect(!agent.sentMethods().contains("authenticate"))
        await session.close()
    }

    @Test func mcpServersGetTheTypeV2Requires() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPV2Agent(transport: peer)
        let session = ACPClientSession(
            transport: client, cwd: "/tmp/project",
            mcpServers: [.object(["name": "files", "command": "/bin/echo", "args": .array([]), "env": .array([])])],
            preferredProtocolVersion: 2)
        try await session.newSession()
        let servers = agent.params(of: "session/new")?["mcpServers"]?.arrayValue
        #expect(servers?.first?.string("type") == "stdio")
        await session.close()
    }

    // MARK: The default stays v1

    @Test func aV2SessionLeavesTheRealV1PathAlone() async throws {
        // The same scripted v1 agent, a default session: no v2 shapes, as `ACPV1CompatibilityTests` pins.
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        let session = ACPClientSession(transport: client, cwd: "/tmp/project")
        try await session.connect()
        #expect(agent.lastInitializeParams.get()?["info"] == nil)
        #expect(session.negotiatedProtocolVersion == 1)
        await session.close()
    }
}
