@testable import AgentKit
import Foundation
import Testing

private struct EndpointCommandTool: AgentTool {
    let ran: ACPLocked<[String]>
    var risk: ToolRisk { .command }
    var definition: ToolDefinition {
        ToolDefinition(name: "run_command", description: "run", parameters: [ToolParameter("command", .string, "cmd")])
    }
    func approvalRequest(for arguments: ToolArguments, context: ToolContext) async -> ApprovalRequest? {
        ApprovalRequest(title: "Run command", command: (try? arguments.string("command")) ?? "")
    }
    func run(_ arguments: ToolArguments, context: ToolContext) async throws -> String {
        let command = try arguments.string("command")
        ran.mutate { $0.append(command) }
        return "ran: \(command)"
    }
}

/// Phase 2 verification: a second ACP client (`ACPClientSession`) drives `ACPAgentEndpoint`
/// over the in-memory pair — the same oracle shape as the fake-agent tests, reversed.
@Suite struct ACPAgentEndpointTests {
    private func rig(
        turns: [MockTurn], tools: [any AgentTool] = [], mode: PermissionMode = .acceptEdits,
        hostServices: ACPHostServices = ACPHostServices(),
        endpointStore: SessionStore? = nil,
        recording: ACPLocked<[ACPRecording.Entry]>? = nil, supportsSubagents: Bool = false,
        turnSource: ACPLocked<[MockTurn]>? = nil
    ) throws -> (client: ACPClientSession, endpoint: ACPAgentEndpoint, task: Task<Void, Never>, project: TempProject, created: ACPLocked<AgentSession?>, clients: ACPLocked<[MockLLMClient]>) {
        let project = try TempProject(files: ["a.txt": "hello"])
        let created = ACPLocked<AgentSession?>(nil)
        let clients = ACPLocked<[MockLLMClient]>([])
        let (clientTransport, agentTransport) = ACPInMemoryTransport.pair()
        let endpoint = ACPAgentEndpoint(transport: agentTransport, sessionStore: endpointStore) { request in
            let mock = MockLLMClient(turns: turnSource?.get() ?? turns)
            clients.mutate { $0.append(mock) }
            let session = AgentSession(
                client: mock, tools: tools,
                workspace: ACPRemoteWorkspace(local: project.workspace, remoteFileReader: request.remoteFileReader),
                configuration: AgentConfiguration(model: "mock", mode: mode),
                history: request.history, totalUsage: request.totalUsage,
                sessionID: request.sessionID ?? UUID())
            created.set(session)
            return session
        }
        let task = Task { await endpoint.run() }
        let wire: any ACPTransport = if let recording {
            ACPRecordingTransport(wrapping: clientTransport) { entry in recording.mutate { $0.append(entry) } }
        } else { clientTransport }
        let client = ACPClientSession(transport: wire, hostServices: hostServices, cwd: project.root.path,
                                      supportsSubagents: supportsSubagents)
        return (client, endpoint, task, project, created, clients)
    }

    /// P2.4: Umbra as an agent (`UmbraACP`) stays v1. A client that asks for 2 gets 1, which v2 allows.
    @Test func theEndpointAnswersOneToAClientThatAsksForTwo() async throws {
        let project = try TempProject(files: [:])
        let (clientTransport, agentTransport) = ACPInMemoryTransport.pair()
        let endpoint = ACPAgentEndpoint(transport: agentTransport, sessionStore: nil) { request in
            AgentSession(
                client: MockLLMClient(turns: []), tools: [], workspace: project.workspace,
                configuration: AgentConfiguration(model: "mock", mode: .acceptEdits), history: request.history)
        }
        let task = Task { await endpoint.run() }
        defer { task.cancel() }
        let outcome = await ACPVersionProbe.run(transport: clientTransport)
        guard case .answeredLower(let version, _) = outcome else {
            Issue.record("expected an answer of 1: \(outcome)")
            return
        }
        #expect(version == 1)
    }

    @Test func loadReplaysOnceAndResumeDoesNotRunOrReplayTools() async throws {
        let entries = ACPLocked<[ACPRecording.Entry]>([])
        let ran = ACPLocked<[String]>([])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rig = try rig(turns: [
            .toolCalls((id: "c1", name: "run_command", arguments: #"{"command":"pwd"}"#)), .text("answer")
        ], tools: [EndpointCommandTool(ran: ran)], mode: .manual,
           endpointStore: SessionStore(directory: directory), recording: entries)
        defer { rig.task.cancel() }
        let id = try await rig.client.newSession()
        for await event in await rig.client.send("go") {
            if case .approvalRequested(let request) = event {
                await rig.client.resolveApproval(callID: request.callID, decision: .approve)
            }
        }
        entries.set([])
        try await rig.client.loadSession(id: id)
        let frames = entries.get().filter { $0.side == .agent }.compactMap(\.frame)
        let kinds = frames.compactMap { $0["params"]?["update"]?.string("sessionUpdate") }
        #expect(kinds == ["user_message_chunk", "tool_call", "tool_call_update", "tool_call_update", "agent_message_chunk"])
        #expect(!frames.contains { $0.string("method") == "session/request_permission" })
        entries.set([])
        try await rig.client.resumeSession(id: id)
        #expect(!entries.get().contains { $0.side == .agent && $0.frame?.string("method") != nil })
        #expect(ran.get() == ["pwd"])
        await rig.endpoint.stop()
    }

    @Test func outboundExploreCurrentlyReportsOnlyTheParentResult() async throws {
        // Capability audit: a native call ID is not a persistent ACP child session ID.
        let child = MockLLMClient(turns: [.text("child report")])
        let rig = try rig(turns: [
            .toolCalls((id: "x", name: "explore", arguments: #"{"task":"find the entry point"}"#)),
            .text("parent answer")
        ], tools: [ExploreTool(childClient: child), ReadFileTool()], supportsSubagents: true)
        defer { rig.task.cancel() }
        let events = await collectACP(await rig.client.send("inspect"))
        #expect(child.requests.count == 1)
        #expect(events.contains { if case .toolCallFinished("x", _, let result) = $0 { result.text.contains("child report") } else { false } })
        #expect(await rig.client.childSessions.isEmpty)
        #expect(!events.contains(.textDelta("child report")))
        await rig.endpoint.stop()
    }

    @Test func updateMappingIsTheClientTableReversed() {
        #expect(ACPAgentEndpoint.update(for: .textDelta("hi"))?["sessionUpdate"]?.stringValue == "agent_message_chunk")
        #expect(ACPAgentEndpoint.update(for: .reasoningDelta("t"))?["sessionUpdate"]?.stringValue == "agent_thought_chunk")
        let finished = ACPAgentEndpoint.update(for: .toolCallFinished(id: "1", name: "x", output: ToolOutput("bad", isError: true)))
        #expect(finished?["status"]?.stringValue == "failed")
        #expect(ACPAgentEndpoint.update(for: .runEnded(.completed)) == nil)
        let plan = ACPAgentEndpoint.update(for: .todosUpdated([TodoItem("a", .inProgress)]))
        #expect(plan?["entries"]?.arrayValue?.first?["status"]?.stringValue == "in_progress")
    }

    @Test func textTurnFromASecondClient() async throws {
        let rig = try rig(turns: [.text("Hello from AgentKit")])
        defer { rig.task.cancel() }
        let events = await collectACP(await rig.client.send("hi"))
        let text = events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined()
        #expect(text == "Hello from AgentKit")
        #expect(events.last == .runEnded(.completed))
        // Modes are Umbra's permission modes, agent-defined over ACP.
        #expect(await rig.client.modeState?.availableModes.map(\.id) == PermissionMode.allCases.map(\.rawValue))
        #expect(await rig.client.currentModeId == PermissionMode.acceptEdits.rawValue)
        #expect(await rig.endpoint.sessionIDs.count == 1)
        await rig.endpoint.stop()
    }

    @Test func approvalRoundTripsThroughRequestPermission() async throws {
        let ran = ACPLocked<[String]>([])
        let rig = try rig(
            turns: [
                .toolCalls((id: "c1", name: "run_command", arguments: #"{"command":"git status"}"#)),
                .text("done")
            ],
            tools: [EndpointCommandTool(ran: ran)], mode: .manual)
        defer { rig.task.cancel() }
        var events: [AgentEvent] = []
        for await event in await rig.client.send("go") {
            events.append(event)
            if case .approvalRequested(let request) = event {
                await rig.client.resolveApproval(callID: request.callID, decision: .approve)
            }
        }
        #expect(ran.get() == ["git status"])
        #expect(events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() == "done")
        #expect(events.last == .runEnded(.completed))
        await rig.endpoint.stop()
    }

    @Test func denialStopsTheTool() async throws {
        let ran = ACPLocked<[String]>([])
        let rig = try rig(
            turns: [
                .toolCalls((id: "c1", name: "run_command", arguments: #"{"command":"rm x"}"#)),
                .text("ok, skipped")
            ],
            tools: [EndpointCommandTool(ran: ran)], mode: .manual)
        defer { rig.task.cancel() }
        for await event in await rig.client.send("go") {
            if case .approvalRequested(let request) = event {
                await rig.client.resolveApproval(callID: request.callID, decision: .deny(note: nil))
            }
        }
        #expect(ran.get().isEmpty)
        await rig.endpoint.stop()
    }

    @Test func setModeReachesTheSession() async throws {
        let rig = try rig(turns: [.text("x")])
        defer { rig.task.cancel() }
        _ = try await rig.client.newSession()
        try await rig.client.setAgentMode(PermissionMode.plan.rawValue)
        let session = try #require(rig.created.get())
        #expect(await session.currentMode == .plan)
        await rig.endpoint.stop()
    }

    @Test func cancelEndsThePromptAsCancelled() async throws {
        let slow = MockTurn([.textDelta("slow"), .finished(.completed)], delayPerEvent: .seconds(10))
        let rig = try rig(turns: [slow])
        defer { rig.task.cancel() }
        let collector = Task { await collectACP(await rig.client.send("go")) }
        try await eventually("the model was never asked") { rig.clients.get().contains { !$0.requests.isEmpty } }
        await rig.client.stop()
        let events = await collector.value
        #expect(events.last == .runEnded(.stopped))
        await rig.endpoint.stop()
    }

    @Test func optionLessQuestionIsElicitedAsFreeText() async throws {
        let asked = ACPLocked<[String]>([])
        let rig = try rig(
            turns: [
                .toolCalls((id: "q1", name: "ask_user", arguments: #"{"question":"Pick a color"}"#)),
                .text("answered")
            ],
            tools: [AskUserTool()],
            hostServices: ACPHostServices(askText: { prompt in
                asked.mutate { $0.append(prompt.title) }
                return "blue"
            }))
        defer { rig.task.cancel() }
        let events = await collectACP(await rig.client.send("go"))
        #expect(asked.get() == ["Pick a color"])
        #expect(events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() == "answered")
        #expect(events.last == .runEnded(.completed))
        let toolOutput = try #require(rig.clients.get().first?.requests.last?.items.last)
        guard case .toolOutput(_, let output) = toolOutput else {
            Issue.record("expected the answer in the history")
            return
        }
        #expect(output.contains("blue"))
        await rig.endpoint.stop()
    }

    @Test func declinedElicitationDismissesTheQuestion() async throws {
        let rig = try rig(
            turns: [
                .toolCalls((id: "q1", name: "ask_user", arguments: #"{"question":"Pick a color"}"#)),
                .text("skipped")
            ],
            tools: [AskUserTool()],
            hostServices: ACPHostServices(askText: { _ in nil }))
        defer { rig.task.cancel() }
        let events = await collectACP(await rig.client.send("go"))
        #expect(events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() == "skipped")
        #expect(events.last == .runEnded(.completed))
        await rig.endpoint.stop()
    }

    @Test func missingLocalFileReadsThroughToTheClient() async throws {
        let read = ACPLocked<[String]>([])
        let rig = try rig(
            turns: [
                .toolCalls((id: "r1", name: "read_file", arguments: #"{"path":"remote.txt"}"#)),
                .text("done")
            ],
            tools: ReadOnlyTools.all(),
            hostServices: ACPHostServices(readTextFile: { request in
                read.mutate { $0.append(request.path) }
                return "content from the client"
            }))
        defer { rig.task.cancel() }
        // The endpoint workspace is local-only; wrap it so a local miss reads the client.
        let events = await collectACP(await rig.client.send("go"))
        #expect(events.last == .runEnded(.completed))
        #expect(read.get() == ["remote.txt"])
        let toolOutput = try #require(rig.clients.get().first?.requests.last?.items.last)
        guard case .toolOutput(_, let output) = toolOutput else {
            Issue.record("expected the remote text in the history")
            return
        }
        #expect(output.contains("content from the client"))
        await rig.endpoint.stop()
    }

    @Test func lifecycleListResumeDelete() async throws {
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-store-\(UUID().uuidString)", isDirectory: true)
        let rig = try rig(turns: [.text("x")], endpointStore: SessionStore(directory: storeDir))
        defer { rig.task.cancel() }
        let id = try await rig.client.newSession()
        let listed = try await rig.client.listSessions(cwd: rig.project.root.path)
        let ids = (listed["sessions"]?.arrayValue ?? []).compactMap { $0.string("sessionId") }
        #expect(ids.contains(id))
        let elsewhere = try await rig.client.listSessions(cwd: "/nowhere")
        #expect((elsewhere["sessions"]?.arrayValue ?? []).isEmpty)
        #expect(try await rig.client.resumeSession(id: id) == id)
        // Deleting an unknown id succeeds silently.
        try await rig.client.deleteSession(id: UUID().uuidString)
        try await rig.client.deleteSession(id: id)
        let relisted = try await rig.client.listSessions(cwd: rig.project.root.path)
        let relistedIDs = (relisted["sessions"]?.arrayValue ?? []).compactMap { $0.string("sessionId") }
        #expect(relistedIDs.isEmpty)
        await #expect(throws: (any Error).self) { try await rig.client.loadSession(id: id) }
        await rig.endpoint.stop()
    }

    @Test func configOptionRoundTripsAndAutoAllows() async throws {
        let ran = ACPLocked<[String]>([])
        let rig = try rig(
            turns: [
                .toolCalls((id: "c1", name: "run_command", arguments: #"{"command":"git status"}"#)),
                .text("done")
            ],
            tools: [EndpointCommandTool(ran: ran)], mode: .manual,
            endpointStore: SessionStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("acp-store-\(UUID().uuidString)", isDirectory: true)))
        defer { rig.task.cancel() }
        let id = try await rig.client.newSession()
        let options = try await rig.client.setConfigOption(sessionId: id, configId: "permissions", value: "auto-allow")
        #expect(options.count == 1)
        #expect(options.first?.currentValueDescription == "auto-allow")
        // The new value is reflected on later session responses too.
        _ = try await rig.client.loadSession(id: id)
        #expect(await rig.client.configOptions.first?.currentValueDescription == "auto-allow")
        // Auto-allow approves without asking the client: no approval card appears.
        let events = await collectACP(await rig.client.send("go"))
        #expect(!events.contains { if case .approvalRequested = $0 { true } else { false } })
        #expect(ran.get() == ["git status"])
        #expect(events.last == .runEnded(.completed))
        await #expect(throws: (any Error).self) {
            try await rig.client.setConfigOption(sessionId: id, configId: "nope", value: "x")
        }
        await rig.endpoint.stop()
    }

    @Test func closeCancelsTheInflightPrompt() async throws {
        let slow = MockTurn([.textDelta("slow"), .finished(.completed)], delayPerEvent: .seconds(10))
        let rig = try rig(turns: [slow], endpointStore: SessionStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("acp-store-\(UUID().uuidString)", isDirectory: true)))
        defer { rig.task.cancel() }
        let id = try await rig.client.newSession()
        let collector = Task { await collectACP(await rig.client.send("go")) }
        try await eventually("the model was never asked") { rig.clients.get().contains { !$0.requests.isEmpty } }
        try await rig.client.closeSession(id: id)
        let events = await collector.value
        #expect(events.last == .runEnded(.stopped))
        // The store keeps the snapshot, so the closed session still loads.
        _ = try await rig.client.loadSession(id: id)
        await rig.endpoint.stop()
    }

    @Test func sessionsSurviveARestartThroughTheStore() async throws {
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-store-\(UUID().uuidString)", isDirectory: true)
        let store = SessionStore(directory: storeDir)
        let turns = ACPLocked([MockTurn.text("first answer"), MockTurn.text("second answer")])
        let clients = ACPLocked<[MockLLMClient]>([])
        let project = try TempProject(files: ["a.txt": "hello"])
        func textOf(_ events: [AgentEvent]) -> String {
            events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined()
        }
        func makePair() -> (ACPClientSession, ACPAgentEndpoint, Task<Void, Never>) {
            let (clientTransport, agentTransport) = ACPInMemoryTransport.pair()
            let endpoint = ACPAgentEndpoint(transport: agentTransport, sessionStore: store) { request in
                let myTurns = Array(turns.get().prefix(1))
                turns.mutate { $0 = Array($0.dropFirst()) }
                let mock = MockLLMClient(turns: myTurns)
                clients.mutate { $0.append(mock) }
                return AgentSession(
                    client: mock, tools: [], workspace: project.workspace,
                    configuration: AgentConfiguration(model: "mock"),
                    history: request.history, totalUsage: request.totalUsage,
                    sessionID: request.sessionID ?? UUID())
            }
            return (ACPClientSession(transport: clientTransport, cwd: project.root.path), endpoint, Task { await endpoint.run() })
        }
        let first = makePair()
        let id = try await first.0.newSession()
        #expect(textOf(await collectACP(await first.0.send("first"))) == "first answer")
        await first.1.stop()
        first.2.cancel()
        let second = makePair()
        _ = try await second.0.loadSession(id: id)
        #expect(textOf(await collectACP(await second.0.send("second"))) == "second answer")
        // The restored session sent the earlier conversation to the model again.
        let historyTexts = clients.get()[1].requests.first?.items.compactMap { item -> String? in
            if case .user(let text) = item { text } else { nil }
        } ?? []
        #expect(historyTexts.contains("first"))
        await second.1.stop()
        second.2.cancel()
    }
}
