// swiftlint:disable file_length
@testable import AgentKit
import Foundation
import Testing

/// Child sessions (`subagent_update`): routing, ownership, cancellation, replay and isolation.
@Suite struct ACPSubagentTests {
// swiftlint:disable:previous type_body_length
    private static let root = "fake-session-1"
    private static let cancellable: JSONValue = .object(["cancel": .object([:])])
    private static let running: JSONValue = .object(["state": "running"])

    private func setUp(
        hostServices: ACPHostServices = ACPHostServices(), supportsSubagents: Bool = true,
        mode: PermissionMode = .acceptEdits
    ) async -> (ACPClientSession, FakeACPAgent) {
        let (clientTransport, agentTransport) = acpPair()
        let agent = await FakeACPAgent.make(transport: agentTransport)
        let session = ACPClientSession(
            transport: clientTransport, hostServices: hostServices, cwd: "/tmp/project", mode: mode,
            supportsSubagents: supportsSubagents)
        return (session, agent)
    }

    /// Collects a run, letting the test act on each event while the agent is still waiting.
    private func drive(
        _ stream: AsyncStream<AgentEvent>, _ onEvent: (AgentEvent, [AgentEvent]) async -> Void
    ) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await event in stream {
            events.append(event)
            await onEvent(event, events)
        }
        return events
    }

    private func until(_ condition: () async -> Bool) async {
        for _ in 0..<300 {
            if await condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for a condition")
    }

    private func childEvents(_ events: [AgentEvent], _ id: String) -> [AgentEvent] {
        events.compactMap { if case let .subagent(child, event) = $0, child == id { event } else { nil } }
    }

    private func approvals(_ events: [AgentEvent]) -> [String?] {
        events.compactMap { event in
            switch event {
            case .approvalRequested:
                .some(nil)
            case .subagent(let id, .approvalRequested):
                .some(id)
            default:
                nil
            }
        }
    }

    private func status(_ session: ACPClientSession, _ id: String) async -> SubagentSessionStatus? {
        await session.childSessions.first { $0.id == id }
    }

    private func isEnding(_ event: AgentEvent) -> Bool {
        if case .runEnded = event { true } else { false }
    }

    @Test func subagentsAdvertisedOnlyWhenTheHostOptsIn() async throws {
        for supported in [true, false] {
            let (session, agent) = await setUp(supportsSubagents: supported)
            _ = try await session.newSession()
            let advertised = agent.lastInitializeParams.get()?["clientCapabilities"]?["subagents"]
            #expect(advertised == (supported ? .object([:]) : nil))
        }
    }

    @Test func childTrafficIsRoutedToItsOwner() async throws {
        let (session, agent) = await setUp()
        agent.onPrompt = { agent, _ in
            await agent.announce("A", title: "First")
            await agent.announce("B")
            await agent.announce("G", parent: "A")
            await agent.announce("Y", parent: "X")
            await agent.toolCall(sessionId: Self.root, id: "t1", title: "Root tool")
            await agent.toolCall(sessionId: "A", id: "t1", title: "A tool")
            await agent.toolCall(sessionId: "X", id: "t9", title: "Foreign tool")
            await agent.toolCall(sessionId: "B", id: "t1", title: "B tool")
            await agent.toolCall(sessionId: "G", id: "t1", title: "G tool")
            await agent.emitText("root")
            for (id, text) in [("A", "from A"), ("X", "foreign")] {
                await agent.emit(sessionId: id, update: .object([
                    "sessionUpdate": "agent_message_chunk", "content": .object(["type": "text", "text": .string(text)])
                ]))
            }
            return "end_turn"
        }
        let events = await drive(await session.send("Go")) { _, _ in }

        let topText = events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined()
        #expect(topText == "root")
        let topStarted = events.compactMap { if case .toolCallStarted(_, let name) = $0 { name } else { nil } }
        #expect(topStarted == ["Root tool"])
        for (id, name) in [("A", "A tool"), ("B", "B tool"), ("G", "G tool")] {
            let started = childEvents(events, id).compactMap { if case .toolCallStarted(_, let n) = $0 { n } else { nil } }
            #expect(started == [name])
        }
        #expect(childEvents(events, "A").contains(.textDelta("from A")))
        #expect(childEvents(events, "X").isEmpty && childEvents(events, "Y").isEmpty)
        #expect(await session.childSessions.map(\.id) == ["A", "B", "G"])
        #expect(await status(session, "G")?.parentID == "A")
        #expect(await status(session, "A")?.title == "First")
        #expect(events.filter(isEnding) == [.runEnded(.completed)])
    }

    @Test func sameToolIDInParentAndChildResolvesSeparately() async throws {
        let (session, agent) = await setUp()
        let rootOutcome = ACPLocked<String?>(nil)
        let childOutcome = ACPLocked<String?>(nil)
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            async let mine = agent.requestPermission(sessionId: Self.root, toolCallId: "perm-1")
            async let theirs = agent.requestPermission(sessionId: "A", toolCallId: "perm-1")
            rootOutcome.set(await mine)
            childOutcome.set(await theirs)
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, events in
            guard approvals(events).count == 2, childOutcome.get() == nil, await !session.awaitingApproval.isEmpty,
                  await !session.awaitingApproval(childSessionID: "A").isEmpty else { return }
            await session.resolveApproval(callID: "perm-1", childSessionID: "A", decision: .approve)
            #expect(await session.awaitingApproval == ["perm-1"])
            await session.resolveApproval(callID: "perm-1", decision: .deny(note: nil))
        }
        #expect(childOutcome.get() == "allow-once")
        #expect(rootOutcome.get() == "reject-once")
    }

    @Test func stoppingAChildLeavesSiblingAndParentRunning() async throws {
        let (session, agent) = await setUp()
        let outcomes = ACPLocked<[String: String]>([:])
        agent.onPrompt = { agent, _ in
            await agent.announce("A", capabilities: Self.cancellable, state: Self.running)
            await agent.announce("B", capabilities: Self.cancellable, state: Self.running)
            async let a = agent.requestPermission(sessionId: "A", toolCallId: "p")
            async let b = agent.requestPermission(sessionId: "B", toolCallId: "p")
            let (first, second) = await (a, b)
            outcomes.set(["A": first ?? "", "B": second ?? ""])
            return "end_turn"
        }
        var acted = false
        let events = await drive(await session.send("Go")) { _, events in
            guard !acted, approvals(events).count == 2 else {
                return
            }
            acted = true
            await session.stopChild(sessionID: "A")
            await until { !agent.cancelParams.get().isEmpty }
            #expect(agent.cancelParams.get() == [.object(["sessionId": "A"])])
            #expect(await session.awaitingApproval(childSessionID: "A").isEmpty)
            #expect(await session.awaitingApproval(childSessionID: "B") == ["p"])
            await session.resolveApproval(callID: "p", childSessionID: "B", decision: .approve)
        }
        #expect(outcomes.get() == ["A": "cancelled", "B": "allow-once"])
        #expect(childEvents(events, "A").contains { event in
            if case .toolCallFinished("p", _, let output) = event { output.isError } else { false }
        })
        #expect(events.filter(isEnding) == [.runEnded(.completed)])
    }

    @Test func childWithoutCancelCapabilityCannotBeStopped() async throws {
        let (session, agent) = await setUp()
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            await agent.announce("B", capabilities: .object(["cancel": .null]))
            await agent.announce("C", capabilities: Self.cancellable)
            await agent.announce("C", capabilities: .object([:]))
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, _ in }
        for id in ["A", "B", "C", "unknown"] { await session.stopChild(sessionID: id) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(agent.cancelParams.get().isEmpty)
        #expect(await session.childSessions.allSatisfy { !$0.canCancel })
    }

    @Test func foreignSessionCannotTriggerHostActions() async throws {
        let calls = ACPLocked(0)
        let services = ACPHostServices(
            readTextFile: { _ in calls.mutate { $0 += 1 }; return "" },
            writeTextFile: { _ in calls.mutate { $0 += 1 } },
            createTerminal: { _ in calls.mutate { $0 += 1 }; return "term" },
            askText: { _ in calls.mutate { $0 += 1 }; return "yes" })
        let (session, agent) = await setUp(hostServices: services)
        let refusals = ACPLocked<[String]>([])
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            await agent.announce("B", parent: "A")
            await agent.announce("B")
            await agent.announce("A", parent: "B")
            await agent.announce("A", parent: "A")
            await agent.announce(Self.root, parent: "A")
            for (method, extra) in [
                ("fs/read_text_file", ["path": "/tmp/project/a"]),
                ("fs/write_text_file", ["path": "/tmp/project/a", "content": "x"]),
                ("terminal/create", ["command": "ls"]),
                ("elicitation/create", ["message": "?"]),
                ("session/request_permission", [:])
            ] as [(String, [String: String])] {
                var params = extra.mapValues(JSONValue.string)
                params["sessionId"] = "X"
                agent.fsError.set(nil)
                if await agent.request(method, params) == nil {
                    refusals.mutate { $0.append(String((agent.fsError.get() ?? "").prefix(6))) }
                }
            }
            return "end_turn"
        }
        let events = await drive(await session.send("Go")) { _, _ in }
        #expect(refusals.get() == Array(repeating: "-32602", count: 5))
        #expect(calls.get() == 0)
        #expect(approvals(events).isEmpty)
        #expect(await session.childSessions.map(\.id) == ["A", "B"])
        #expect(await status(session, "A")?.parentID == Self.root)
        #expect(await status(session, "B")?.parentID == "A")
    }

    @Test func withoutTheCapabilityBehaviourIsUnchanged() async throws {
        let writes = ACPLocked(0)
        let (session, agent) = await setUp(
            hostServices: ACPHostServices(readTextFile: nil) { _ in writes.mutate { $0 += 1 } },
            supportsSubagents: false)
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            await agent.toolCall(sessionId: "A", id: "t1")
            _ = await agent.writeFile(path: "/tmp/project/a", content: "root")
            await agent.request("fs/write_text_file", ["sessionId": "A", "path": "/tmp/project/b", "content": "x"])
            return "end_turn"
        }
        let events = await drive(await session.send("Go")) { _, _ in }
        #expect(!events.contains { if case .subagent = $0 { true } else { false } })
        #expect(!events.contains { if case .subagentSession = $0 { true } else { false } })
        #expect(await session.childSessions.isEmpty)
        #expect(writes.get() == 1)
        #expect(agent.fsError.get()?.hasPrefix("-32602") == true)
        #expect(events.last == .runEnded(.completed))
    }

    @Test func childFileAndTerminalRequestsUseTheHostAndStayOwned() async throws {
        let writes = ACPLocked<[String]>([])
        let services = ACPHostServices(
            writeTextFile: { request in writes.mutate { $0.append(request.sessionId) } },
            createTerminal: { _ in "term-A" },
            terminalOutput: { _ in ACPTerminalOutput(output: "hi") })
        let (session, agent) = await setUp(hostServices: services)
        let results = ACPLocked<[Bool]>([])
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            await agent.announce("B")
            let wrote = await agent.request("fs/write_text_file", ["sessionId": "A", "path": "/tmp/project/a", "content": "x"])
            let created = await agent.request("terminal/create", ["sessionId": "A", "command": "ls"])
            let mine = await agent.request("terminal/output", ["sessionId": "A", "terminalId": "term-A"])
            let sibling = await agent.request("terminal/output", ["sessionId": "B", "terminalId": "term-A"])
            let parent = await agent.request("terminal/output", ["sessionId": .string(Self.root), "terminalId": "term-A"])
            results.set([wrote, created, mine, sibling, parent].map { $0 != nil })
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, _ in }
        #expect(results.get() == [true, true, true, false, false])
        #expect(writes.get() == ["A"])
        #expect(await session.fileEffectOwners["/tmp/project/a"] == ["A"])
    }

    @Test func planModeRefusesAChildsWritesAndTerminals() async throws {
        let calls = ACPLocked(0)
        let services = ACPHostServices(
            writeTextFile: { _ in calls.mutate { $0 += 1 } },
            createTerminal: { _ in calls.mutate { $0 += 1 }; return "t" })
        let (session, agent) = await setUp(hostServices: services, mode: .plan)
        let outcome = ACPLocked<String?>(nil)
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            await agent.request("fs/write_text_file", ["sessionId": "A", "path": "/tmp/project/a", "content": "x"])
            await agent.request("terminal/create", ["sessionId": "A", "command": "ls"])
            outcome.set(await agent.requestPermission(sessionId: "A", toolCallId: "p"))
            return "end_turn"
        }
        let events = await drive(await session.send("Go")) { _, _ in }
        #expect(calls.get() == 0)
        #expect(outcome.get() == "reject-once")
        #expect(approvals(events).isEmpty)
    }

    @Test func aChildAskingWithNoRunOnScreenIsCancelled() async throws {
        let (session, agent) = await setUp()
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, _ in }
        #expect(await agent.requestPermission(sessionId: "A", toolCallId: "late") == "cancelled")
        #expect(await session.awaitingApproval(childSessionID: "A").isEmpty)
    }

    @Test func loadReplayIsHistoricalUntilTheResponse() async throws {
        let (session, agent) = await setUp()
        let seen = ACPLocked<[AgentEvent]>([])
        let stream = await session.childEvents()
        let reader = Task { for await event in stream { seen.mutate { $0.append(event) } } }
        defer { reader.cancel() }
        agent.onLoad = { agent in
            await agent.announce("A", parent: "old", title: "Past", capabilities: Self.cancellable, state: Self.running)
            await agent.emit(sessionId: "A", update: .object([
                "sessionUpdate": "agent_message_chunk", "content": .object(["type": "text", "text": "replayed"])
            ]))
        }
        _ = try await session.loadSession(id: "old")
        let past = await status(session, "A")
        #expect(past?.title == "Past")
        #expect(past?.canCancel == false && past?.activity == nil && past?.isLive == false)

        agent.onPrompt = { agent, _ in
            await agent.announce("A", parent: "old", capabilities: Self.cancellable, state: Self.running)
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, _ in }
        let now = await status(session, "A")
        #expect(now?.canCancel == true && now?.activity == .running && now?.isLive == true)
        await session.close()
        await reader.value
        #expect(childEvents(seen.get(), "A").isEmpty, "replayed history is not sent again")
    }

    @Test func disconnectResolvesChildRequestsAndMarksChildrenUnknown() async throws {
        let (session, agent) = await setUp()
        agent.onPrompt = { agent, _ in
            await agent.announce("A", capabilities: Self.cancellable, state: Self.running)
            await agent.requestPermission(sessionId: "A", toolCallId: "p")
            return "end_turn"
        }
        var crashed = false
        let events = await drive(await session.send("Go")) { _, events in
            guard !crashed, approvals(events).count == 1 else {
                return
            }
            crashed = true
            await agent.crash()
        }
        let child = await status(session, "A")
        #expect(child?.activity == .unknown && child?.canCancel == false && child?.isLive == false)
        #expect(await session.awaitingApproval(childSessionID: "A").isEmpty)
        #expect(childEvents(events, "A").contains { if case .toolCallFinished("p", _, _) = $0 { true } else { false } })
        #expect(events.filter(isEnding).count == 1)
        if case .runEnded(.failed) = events.last {} else { Issue.record("Expected a failed ending") }
    }

    @Test func childModeConfigAndCommandsDoNotTouchTheParent() async throws {
        let (session, agent) = await setUp()
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            for update: JSONValue in [
                .object(["sessionUpdate": "current_mode_update", "currentModeId": "plan"]),
                .object(["sessionUpdate": "config_option_update", "configOptions": .array([])]),
                .object(["sessionUpdate": "available_commands_update",
                         "availableCommands": .array([.object(["name": "child-only"])])]),
                .object(["sessionUpdate": "session_info_update", "title": "Renamed"])
            ] {
                await agent.emit(sessionId: "A", update: update)
            }
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, _ in }
        #expect(await session.currentModeId == "agent")
        #expect(await session.configOptions.map(\.id) == ["model"])
        #expect(await session.availableCommands.isEmpty)
        #expect(await status(session, "A")?.title == "Renamed")
    }

    @Test func messagesAndLinksAreRecorded() async throws {
        let (session, agent) = await setUp()
        agent.onPrompt = { agent, _ in
            await agent.announce("A")
            await agent.emit(sessionId: "A", update: .object([
                "sessionUpdate": "session_message", "messageId": "m1",
                "senderSessionId": .string(Self.root), "recipientSessionId": "A",
                "content": .array([.object(["type": "text", "text": "Look at "])])
            ]))
            await agent.emit(sessionId: "A", update: .object([
                "sessionUpdate": "session_message_chunk", "messageId": "m1",
                "content": .object(["type": "text", "text": "the parser."])
            ]))
            await agent.emit(update: .object([
                "sessionUpdate": "tool_call", "toolCallId": "delegate", "title": "Delegate", "status": "completed",
                "content": .array([.object(["type": "session", "sessionId": "A"])])
            ]))
            return "end_turn"
        }
        _ = await drive(await session.send("Go")) { _, _ in }
        #expect(await status(session, "A")?.lastMessage == "Look at the parser.")
        #expect(await status(session, "A")?.linkedCallID == "delegate")
    }

    @Test func childIdleCancelledResolvesItsPendingRequests() async throws {
        let (session, agent) = await setUp()
        let outcome = ACPLocked<String?>(nil)
        agent.onPrompt = { agent, _ in
            await agent.announce("A", state: .object(["state": "requires_action"]))
            outcome.set(await agent.requestPermission(sessionId: "A", toolCallId: "p"))
            return "end_turn"
        }
        var acted = false
        let events = await drive(await session.send("Go")) { _, events in
            guard !acted, approvals(events).count == 1 else {
                return
            }
            acted = true
            await agent.announce("A", state: .object(["state": "idle", "stopReason": "cancelled"]))
        }
        #expect(outcome.get() == "cancelled")
        #expect(childEvents(events, "A").contains { if case .toolCallFinished("p", _, _) = $0 { true } else { false } })
        #expect(await status(session, "A")?.activity == .idle(stopReason: "cancelled", error: nil))
    }

    @Test func childEventsOutliveTheParentsTurn() async throws {
        let (session, agent) = await setUp(hostServices: ACPHostServices(readTextFile: nil) { _ in })
        let seen = ACPLocked<[AgentEvent]>([])
        let stream = await session.childEvents()
        let reader = Task { for await event in stream { seen.mutate { $0.append(event) } } }
        agent.onPrompt = { agent, _ in
            await agent.announce("A", state: Self.running)
            return "end_turn"
        }
        let run = await drive(await session.send("Go")) { _, _ in }
        #expect(!run.contains { if case .subagent = $0 { true } else { false } })
        #expect(!run.contains { if case .subagentSession = $0 { true } else { false } })

        await agent.emit(sessionId: "A", update: .object([
            "sessionUpdate": "agent_message_chunk", "content": .object(["type": "text", "text": "late"])
        ]))
        await agent.toolCall(sessionId: "A", id: "t1", title: "Late tool")
        await agent.request("fs/write_text_file", ["sessionId": "A", "path": "/tmp/project/late", "content": "x"])
        let outcome = ACPLocked<String?>(nil)
        let asking = Task { outcome.set(await agent.requestPermission(sessionId: "A", toolCallId: "p")) }
        await until { await !session.awaitingApproval(childSessionID: "A").isEmpty }
        await session.resolveApproval(callID: "p", childSessionID: "A", decision: .approve)
        await asking.value
        #expect(outcome.get() == "allow-once")
        #expect(await status(session, "A")?.changedFiles == ["/tmp/project/late"])

        await session.close()
        await reader.value
        let events = seen.get()
        #expect(childEvents(events, "A").contains(.textDelta("late")))
        #expect(childEvents(events, "A").contains { if case .toolCallFinished("t1", _, _) = $0 { true } else { false } })
        #expect(childEvents(events, "A").contains { if case .approvalRequested = $0 { true } else { false } })
        #expect(events.contains { if case .subagentSession(let child) = $0 { child.activity == .running } else { false } })
    }

    @Test func wireShapes() throws {
        var capabilities = ACPClientCapabilities()
        #expect(capabilities.jsonValue["subagents"] == nil)
        capabilities.subagents = true
        #expect(capabilities.jsonValue["subagents"] == .object([:]))
        #expect(ACPClientCapabilities(jsonValue: capabilities.jsonValue).subagents)
        #expect(!ACPClientCapabilities(jsonValue: .object(["subagents": .null])).subagents)

        guard case .subagentUpdate(let patch) = ACPSessionUpdate(jsonValue: .object([
            "sessionUpdate": "subagent_update", "sessionId": "c", "title": .null, "description": "d"
        ])) else {
            Issue.record("Not decoded as a subagent update")
            return
        }
        #expect(patch.sessionId == "c")
        #expect(patch.title == .null && patch.description == "d" && patch.state == nil && patch.capabilities == nil)

        let link: JSONValue = .object(["type": "session", "sessionId": "c"])
        #expect(ACPToolCallContent(jsonValue: link) == .session(sessionId: "c"))
        #expect(ACPToolCallContent(jsonValue: link).jsonValue == link)
    }
}
