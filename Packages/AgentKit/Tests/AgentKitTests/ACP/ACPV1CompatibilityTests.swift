import Foundation
import Testing
@testable import AgentKit

/// P2.4: ACP v1 stays the default. These tests pin what a default `ACPClientSession` puts on the wire and how it
/// reacts to an agent's protocol version, so ACP v2 work (opt-in, `docs/ACP_V2_EVALUATION.md`) cannot change it.
/// `Fixtures/ACP/v1-turn.jsonl` is a recorded scripted v1 turn (permission included) played back to a default client.
@Suite struct ACPV1CompatibilityTests {
    /// Methods a v1 client may send. A v2-only method here would mean v2 leaked into the default path.
    private static let v1ClientMethods: Set<String> = [
        "initialize", "authenticate", "session/new", "session/load", "session/resume", "session/list",
        "session/close", "session/delete", "session/prompt", "session/cancel", "session/set_mode",
        "session/set_model", "session/set_config_option",
    ]

    private func drive(_ session: ACPClientSession, prompt: String) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await event in await session.send(prompt) {
            events.append(event)
            if case .approvalRequested(let request) = event {
                await session.resolvePermission(callID: request.callID, optionId: "allow-once")
            }
        }
        return events
    }

    @Test func aDefaultClientSendsAV1Initialize() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        let session = ACPClientSession(transport: client, cwd: "/tmp/project")
        let response = try await session.connect()
        #expect(response.protocolVersion == 1)
        let params = try #require(agent.lastInitializeParams.get())
        #expect(params["protocolVersion"] == .int(1))
        #expect(params["clientInfo"]?.string("name") == "Umbra")
        #expect(params["clientCapabilities"] != nil)
        // v2 renamed these; a v1 agent would ignore them and see no capabilities.
        #expect(params["info"] == nil)
        #expect(params["capabilities"] == nil)
        // Nothing is advertised that no host service provides.
        #expect(params["clientCapabilities"]?["fs"]?["readTextFile"] == .bool(false))
        #expect(params["clientCapabilities"]?["fs"]?["writeTextFile"] == .bool(false))
        #expect(params["clientCapabilities"]?["terminal"] == .bool(false))
        #expect(params["clientCapabilities"]?["subagents"] == nil)
        await session.close()
    }

    @Test func aDefaultClientAdvertisesWhatItsHostServicesProvide() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        let services = ACPHostServices(
            readTextFile: { _ in "" }, writeTextFile: { _ in },
            createTerminal: { _ in "t" }, terminalOutput: { _ in ACPTerminalOutput(output: "", exitCode: 0) })
        let session = ACPClientSession(transport: client, hostServices: services, cwd: "/tmp/project")
        try await session.connect()
        let capabilities = try #require(agent.lastInitializeParams.get()?["clientCapabilities"])
        #expect(capabilities["fs"]?["readTextFile"] == .bool(true))
        #expect(capabilities["fs"]?["writeTextFile"] == .bool(true))
        #expect(capabilities["terminal"] == .bool(true))
        await session.close()
    }

    @Test func aV1AgentIsServedAndNeverSeesV2() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        agent.onPrompt = { agent, _ in
            await agent.emitText("done")
            return "end_turn"
        }
        let entries = ACPLocked<[ACPRecording.Entry]>([])
        let wire = ACPRecordingTransport(wrapping: client) { entry in entries.mutate { $0.append(entry) } }
        let session = ACPClientSession(transport: wire, cwd: "/tmp/project")
        let events = await drive(session, prompt: "go")
        #expect(events.contains { if case .textDelta("done") = $0 { true } else { false } })
        #expect(events.last == .runEnded(.completed))

        let sent = entries.get().filter { $0.side == .client }.compactMap(\.frame)
        let methods = sent.compactMap { $0.string("method") }
        #expect(methods.contains("session/prompt"))
        #expect(Set(methods).isSubset(of: Self.v1ClientMethods), "\(methods)")
        let prompt = try #require(sent.first { $0.string("method") == "session/prompt" })
        #expect(prompt["params"]?["idempotencyKey"] == nil)
        #expect(prompt["params"]?["prompt"]?.arrayValue != nil)
        await session.close()
    }

    @Test func aDefaultClientRefusesAnAgentThatAnswersV2() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        agent.protocolVersion = 2
        let session = ACPClientSession(transport: client, cwd: "/tmp/project")
        await #expect(throws: ACPError.unsupportedProtocolVersion(2)) { try await session.connect() }
        // A refused handshake closes the connection; a second try on the same transport cannot succeed.
        await #expect(throws: ACPError.self) { try await session.connect() }
    }

    @Test func aDefaultClientFailsARunOnAnAgentThatAnswersV2() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        agent.protocolVersion = 2
        let session = ACPClientSession(transport: client, cwd: "/tmp/project")
        let events = await collectACP(await session.send("go"))
        if case .runEnded(.failed) = events.last {} else { Issue.record("expected a failed run: \(events)") }
        #expect(!events.contains { if case .textDelta = $0 { true } else { false } })
    }

    @Test func aRecordedV1TurnPlaysBackToADefaultClient() async throws {
        let text = try fixtureText("ACP/v1-turn.jsonl")
        let replay = try ACPReplayTransport(recording: text)
        let session = ACPClientSession(transport: replay, cwd: "/tmp/project")
        let events = await drive(session, prompt: "run it")
        await session.close()
        // The recording ends with the `session/cancel` that closing sends.
        for _ in 0..<100 where !replay.isComplete { try await Task.sleep(for: .milliseconds(10)) }
        #expect(replay.mismatches.isEmpty, "\(replay.mismatches)")
        #expect(replay.isComplete)
        #expect(events.contains { if case .textDelta("Reading. ") = $0 { true } else { false } })
        #expect(events.contains { if case .approvalRequested = $0 { true } else { false } })
        #expect(events.contains { if case .textDelta("chose allow-once") = $0 { true } else { false } })
        #expect(events.last == .runEnded(.completed))
    }

    /// Regenerates `Fixtures/ACP/v1-turn.jsonl` from the scripted agent: `UMBRA_WRITE_ACP_FIXTURE=<path>`.
    @Test func theFixtureMatchesTheScriptedAgent() async throws {
        let (clientTransport, agentTransport) = acpPair()
        let agent = await FakeACPAgent.make(transport: agentTransport)
        agent.onPrompt = { agent, _ in
            await agent.emitText("Reading. ")
            let outcome = await agent.requestPermission()
            await agent.emitText("chose \(outcome?["outcome"]?["optionId"]?.stringValue ?? "none")")
            return "end_turn"
        }
        let entries = ACPLocked<[ACPRecording.Entry]>([])
        let recording = ACPRecordingTransport(wrapping: clientTransport) { entry in entries.mutate { $0.append(entry) } }
        let session = ACPClientSession(transport: recording, cwd: "/tmp/project")
        _ = await drive(session, prompt: "run it")
        await session.close()
        for _ in 0..<100 where !(entries.get().last?.isClose ?? false) { try await Task.sleep(for: .milliseconds(10)) }
        let text = "// recorded from FakeACPAgent (v1 default client), see ACPV1CompatibilityTests\n"
            + entries.get().map(\.line).joined(separator: "\n") + "\n"
        if let path = ProcessInfo.processInfo.environment["UMBRA_WRITE_ACP_FIXTURE"], !path.isEmpty {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        // The checked-in recording must still describe the same conversation.
        let stored = try ACPRecording.entries(from: try fixtureText("ACP/v1-turn.jsonl"))
        let live = try ACPRecording.entries(from: text)
        func shape(_ list: [ACPRecording.Entry]) -> [String] {
            list.map { entry in
                let method = entry.frame?.string("method") ?? (entry.frame?["error"] != nil ? "error" : "result")
                return "\(entry.side.rawValue):\(entry.isClose ? "closed" : method)"
            }
        }
        #expect(shape(stored) == shape(live))
        // The two recordings may order concurrent frames differently; compare the client's side as a set.
        let clientMethods: (([ACPRecording.Entry]) -> [String]) = { list in
            list.filter { $0.side == .client }.compactMap { $0.frame?.string("method") }.sorted()
        }
        #expect(clientMethods(stored) == clientMethods(live))
    }
}
