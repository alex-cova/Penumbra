@testable import AgentKit
import Foundation
import Testing

/// Record and replay (`docs/harness/agent-harness-11.md`, item 3): a session recorded against the scripted
/// agent, played back by `ACPReplayTransport`, must give the client the same events.
@Suite struct ACPReplayTests {
    /// Events without the parts that differ from run to run.
    private func comparable(_ events: [AgentEvent]) -> [String] {
        events.compactMap { event in
            switch event {
            case .runStarted:
                "runStarted"
            case .textDelta(let text):
                "text:\(text)"
            case .approvalRequested(let request):
                "approval:\(request.title)"
            case .toolCallStarted(_, let name):
                "tool:\(name)"
            case let .toolCallFinished(_, name, output):
                "done:\(name):\(output.isError)"
            case .runEnded(let ending):
                "ended:\(ending)"
            default:
                nil
            }
        }
    }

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

    private func record(onPrompt: @escaping @Sendable (FakeACPAgent, String) async -> String) async throws -> ([ACPRecording.Entry], [AgentEvent]) {
        let (clientTransport, agentTransport) = acpPair()
        let agent = await FakeACPAgent.make(transport: agentTransport)
        agent.onPrompt = onPrompt
        let entries = ACPLocked<[ACPRecording.Entry]>([])
        let recording = ACPRecordingTransport(wrapping: clientTransport) { entry in entries.mutate { $0.append(entry) } }
        let session = ACPClientSession(transport: recording, cwd: "/tmp/project")
        let events = await drive(session, prompt: "run it")
        await session.close()
        // The close marker arrives once the forwarding task sees the stream end.
        for _ in 0..<100 where !(entries.get().last?.isClose ?? false) { try await Task.sleep(for: .milliseconds(10)) }
        return (entries.get(), events)
    }

    @Test func aReplayedSessionGivesTheClientTheSameEvents() async throws {
        let (entries, live) = try await record { agent, _ in
            await agent.emitText("Reading. ")
            let outcome = await agent.requestPermission()
            await agent.emitText("chose \(outcome?["outcome"]?["optionId"]?.stringValue ?? "none")")
            return "end_turn"
        }
        #expect(entries.contains { $0.side == .client && $0.frame?["method"]?.stringValue == "session/prompt" })
        #expect(entries.contains { $0.side == .agent && $0.frame?["method"]?.stringValue == "session/request_permission" })

        // Through the file format and back.
        let text = entries.map(\.line).joined(separator: "\n")
        let replay = try ACPReplayTransport(recording: "// recorded from FakeACPAgent\n" + text)
        let session = ACPClientSession(transport: replay, cwd: "/tmp/project")
        let replayed = await drive(session, prompt: "run it")
        #expect(replay.mismatches.isEmpty, "\(replay.mismatches)")
        #expect(comparable(replayed) == comparable(live))
        #expect(comparable(replayed).contains("text:chose allow-once"))
        await session.close()
    }

    @Test func aClientThatSendsSomethingElseIsAMismatch() async throws {
        let (entries, _) = try await record { agent, _ in
            await agent.emitText("hi")
            return "end_turn"
        }
        // The recording now has the client asking for something else where it sends session/new.
        let edited = entries.map { entry -> ACPRecording.Entry in
            guard entry.side == .client, case .object(var object) = entry.frame, object["method"] == "session/new" else {
                return entry
            }
            object["method"] = "session/other"
            return ACPRecording.Entry(side: .client, frame: .object(object))
        }
        let replay = ACPReplayTransport(edited)
        let session = ACPClientSession(transport: replay, cwd: "/tmp/project")
        let events = await collectACP(await session.send("run it"))
        #expect(replay.mismatches.first?.got.contains("session/new") == true, "\(replay.mismatches)")
        if case .runEnded(.failed) = events.last {} else { Issue.record("the run fails like a disconnect: \(events)") }
    }

    @Test func aRecordedDisconnectEndsTheRunTheSameWay() async throws {
        let (clientTransport, agentTransport) = acpPair()
        let agent = await FakeACPAgent.make(transport: agentTransport)
        agent.onPrompt = { agent, _ in
            await agent.emitText("partial")
            await agent.crash()
            return "end_turn"
        }
        let entries = ACPLocked<[ACPRecording.Entry]>([])
        let recording = ACPRecordingTransport(wrapping: clientTransport) { entry in entries.mutate { $0.append(entry) } }
        // Kept in a local: a session nothing holds ends its run task before the stream finishes.
        let liveSession = ACPClientSession(transport: recording, cwd: "/tmp/project")
        let live = await collectACP(await liveSession.send("go"))
        #expect(entries.get().last?.isClose == true)

        let replay = ACPReplayTransport(entries.get())
        let replaySession = ACPClientSession(transport: replay, cwd: "/tmp/project")
        let replayed = await collectACP(await replaySession.send("go"))
        #expect(replay.mismatches.isEmpty, "\(replay.mismatches)")
        #expect(comparable(replayed) == comparable(live))
        if case .runEnded(.failed) = replayed.last {} else { Issue.record("expected a failed run: \(replayed)") }
    }

    @Test func scrubbingMapsStringsOnly() {
        let value: JSONValue = .object(["token": "sk-abc", "n": 3, "list": .array(["/Users/me/x", .bool(true)])])
        let scrubbed = ACPRecording.mappingStrings(value) { $0.replacingOccurrences(of: "/Users/me", with: "~") }
        #expect(scrubbed["list"]?.arrayValue?.first?.stringValue == "~/x")
        #expect(scrubbed["token"]?.stringValue == "sk-abc")
        #expect(scrubbed["n"] == .int(3))
    }
}

@Suite struct ACPDroppedSessionTests {
    @Test func aSessionNobodyHoldsStillEndsItsStream() async {
        let (clientTransport, agentTransport) = acpPair()
        _ = await FakeACPAgent.make(transport: agentTransport)
        let events = await collectACP(await ACPClientSession(transport: clientTransport, cwd: "/tmp/project").send("go"))
        #expect(events.last == .runEnded(.stopped))
    }
}

extension ACPReplayTests {
    private func recordingServices(_ effects: ACPLocked<[String]>) -> ACPHostServices {
        ACPHostServices(
            writeTextFile: { _ in effects.mutate { $0.append("write") } },
            createTerminal: { _ in effects.mutate { $0.append("create") }; return "t" },
            terminalOutput: { _ in ACPTerminalOutput(output: "released log", exitCode: 0) },
            releaseTerminal: { _ in effects.mutate { $0.append("release") } },
            askText: { _ in effects.mutate { $0.append("form") }; return "answer" })
    }

    @Test func historyCannotRepeatEffectsOrConsumeLiveChildToolIDs() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        let effects = ACPLocked<[String]>([])
        let services = recordingServices(effects)
        let session = ACPClientSession(transport: client, hostServices: services, cwd: "/tmp/project",
                                       permissionTimeout: .seconds(1), supportsSubagents: true)
        let events = ACPLocked<[AgentEvent]>([])
        let children = await session.childEvents()
        let reader = Task { for await event in children { events.mutate { $0.append(event) } } }
        let root = "fake-session-1"
        agent.onLoad = { agent in
            await agent.announce("child")
            for id in [root, "child"] {
                await agent.toolCall(sessionId: id, id: "shared", title: "Old command")
                let outcome = await agent.requestPermission(sessionId: id, toolCallId: "shared")
                #expect(outcome == "cancelled")
            }
            _ = await agent.writeFile(path: "/tmp/project/old", content: "old")
            _ = await agent.createTerminal(command: "old")
            _ = await agent.request("elicitation/create", ["sessionId": .string(root), "message": "old"])
        }
        try await session.loadSession(id: root)
        #expect(effects.get().isEmpty)
        agent.onPrompt = { agent, _ in
            await agent.announce("child", state: .object(["state": "running"]))
            await agent.toolCall(sessionId: "child", id: "shared", title: "Read")
            await agent.toolCall(sessionId: root, id: "shared", title: "[ExecutedCommand 123]", status: "pending")
            await agent.emit(update: .object([
                "sessionUpdate": "tool_call_update", "toolCallId": "shared", "kind": "execute",
                "rawInput": .object(["command": "pwd"])
            ]))
            if let id = await agent.createTerminal(command: "pwd") { await agent.releaseTerminal(id) }
            await agent.emit(update: .object([
                "sessionUpdate": "tool_call_update", "toolCallId": "shared", "status": "completed",
                "content": .array([.object(["type": "terminal", "terminalId": "t"])])
            ]))
            return "end_turn"
        }
        let live = await drive(session, prompt: "go")
        await session.close()
        await reader.value
        #expect(effects.get() == ["create", "release"])
        #expect(live.filter { if case .toolCallStarted("shared", _) = $0 { true } else { false } }.count == 1)
        #expect(live.contains { if case .toolCallArguments("shared", "run_command", let input) = $0 { input.contains("pwd") } else { false } })
        #expect(live.contains { if case .toolCallFinished("shared", _, let output) = $0 { output.text.contains("released log") } else { false } })
        #expect(events.get().filter { if case .subagent("child", .toolCallStarted("shared", _)) = $0 { true } else { false } }.count == 1)
        #expect(!events.get().contains { if case .subagent(_, .approvalRequested) = $0 { true } else { false } })
    }

    @Test func unadvertisedLifecycleRequestsStayLocal() async throws {
        let (client, peer) = acpPair()
        let agent = await FakeACPAgent.make(transport: peer)
        let entries = ACPLocked<[ACPRecording.Entry]>([])
        let wire = ACPRecordingTransport(wrapping: client) { entry in entries.mutate { $0.append(entry) } }
        let session = ACPClientSession(transport: wire, cwd: "/tmp/project")
        try await session.newSession()
        await #expect(throws: ACPError.self) { try await session.resumeSession(id: "x") }
        await #expect(throws: ACPError.self) { try await session.listSessions() }
        await #expect(throws: ACPError.self) { try await session.closeSession(id: "x") }
        await #expect(throws: ACPError.self) { try await session.deleteSession(id: "x") }
        #expect(entries.get().filter { $0.side == .client }.compactMap { $0.frame?.string("method") } == ["initialize", "session/new"])
        #expect(agent.lastInitializeParams.get() != nil)
        await session.close()
    }
}
