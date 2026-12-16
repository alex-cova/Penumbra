// swiftlint:disable file_length type_body_length
import AgentKit
import AgentKitMLX
import Foundation
import JavaIntelligence
import LocalModelStore
@testable import Umbra
import XCTest

/// Subagents with real work: a child's command asks on a card labelled with its agent, and
/// stopping one child leaves the parent running.
@MainActor
final class IDEAgentSubagentTests: XCTestCase, @unchecked Sendable {
    private var project: URL!
    private var hosts: [CommandHost] = []

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            project = FileManager.default.temporaryDirectory
                .appendingPathComponent("agent-sub-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            try? FileManager.default.removeItem(at: project)
        }
    }

    private func makeController(_ turns: [MockTurn]) -> IDEAgentController {
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.agent.tests.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        settings.saveAPIKey("sk-test")
        settings.acceptDisclosure()
        let client = MockLLMClient(turns: turns)
        let host = CommandHost(root: project)
        hosts.append(host)
        let controller = IDEAgentController(settings: settings) { _ in client }
        controller.attach(host: host)
        return controller
    }

    private func makeReactiveController(_ react: @escaping @Sendable (LLMRequest) -> MockTurn) -> IDEAgentController {
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.agent.tests.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        settings.saveAPIKey("sk-test")
        settings.acceptDisclosure()
        let client = ReactiveLLMClient(react)
        let host = CommandHost(root: project)
        hosts.append(host)
        let controller = IDEAgentController(settings: settings) { _ in client }
        controller.attach(host: host)
        return controller
    }

    private func waitFor(_ message: String, timeout: Double = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    /// An external agent announces child sessions; they work on after its own turn has ended.
    func testExternalChildrenOutliveTheTurnAskForPermissionAndStopOnTheirOwn() async throws {
        let store = SessionStore(directory: project.appendingPathComponent("sessions"))
        let (conversation, host) = try externalConversation(store: store)
        conversation.submit(text: "children please")
        await waitFor("the turn ends with a child still asking") {
            !conversation.isRunning && conversation.subagents["B"]?.waiting.isEmpty == false
        }

        let parent = try XCTUnwrap(conversation.subagents["A"])
        let nested = try XCTUnwrap(conversation.subagents["B"])
        XCTAssertEqual(parent.title, "Explore parser")
        XCTAssertEqual(parent.task, "Find the parser")
        XCTAssertEqual(parent.state, .running)
        XCTAssertEqual(nested.parentID, "A")
        XCTAssertEqual(nested.state, .waiting)
        XCTAssertEqual(conversation.subagents.path(to: "B").map(\.id), ["A", "B"])
        XCTAssertEqual(IDEAgentCommandLog.items(parent.entries).map(\.line), ["swift test"])
        XCTAssertTrue(parent.entries.contains { $0.text == "Looking at the parser" })
        XCTAssertEqual(conversation.subagents["C"]?.state, .failed)
        XCTAssertEqual(conversation.subagents["C"]?.problem, "out of tokens")

        // Each child of the chat has one row, the nested one is in its parent's transcript.
        let rows = conversation.entries.filter { !$0.subagentIDs.isEmpty }
        XCTAssertEqual(rows.map(\.subagentIDs), [["A"], ["C"]])
        XCTAssertEqual(parent.entries.filter { $0.kind == .subagent }.map(\.subagentIDs), [["B"]])
        // The nested child's card is reachable from the chat: it is waiting on A's row.
        XCTAssertTrue(conversation.isAwaitingUser)
        XCTAssertEqual(conversation.pendingDecision?.subagentIDs, ["A"])
        let request = try XCTUnwrap(nested.waiting.first?.approval)
        XCTAssertTrue(request.title.hasPrefix("[Check the lexer]"), request.title)
        XCTAssertEqual(
            IDEAgentActivityView.liveRows(conversation.subagents).map { "\($0.child.id)\($0.depth)" }, ["A0", "B1"])

        try await approveChildAndRestore(conversation, host: host, store: store, callID: request.callID)
    }

    private func approveChildAndRestore(
        _ conversation: IDEAgentConversation, host: CommandHost, store: SessionStore, callID: String
    ) async throws {
        conversation.decide(callID: callID, child: "B", .approve)
        XCTAssertFalse(conversation.isAwaitingUser)
        await waitFor("B finishes after its permission") { conversation.subagents["B"]?.state == .finished }
        XCTAssertEqual(conversation.subagents["B"]?.changedFiles, ["out.txt"])
        XCTAssertEqual(conversation.subagents["B"]?.waiting.count, 0)

        let running = try XCTUnwrap(conversation.subagents["A"])
        XCTAssertTrue(conversation.canStopSubagent(running))
        conversation.stopSubagent(id: "A")
        await waitFor("A stops") { conversation.subagents["A"]?.state == .cancelled }
        XCTAssertEqual(conversation.subagents["B"]?.state, .finished, "stopping one child leaves the others")
        XCTAssertFalse(
            conversation.canStopSubagent(try XCTUnwrap(conversation.subagents["A"])),
            "a stopped child still advertises cancel and has nothing to stop")
        let log = try String(contentsOf: project.appendingPathComponent("agent.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("child-permission allow-once"), log)
        XCTAssertTrue(log.contains("cancel A"), log)

        // What the history gives back has the transcripts and no live state.
        await waitFor("the finished children are saved") {
            guard let summary = store.list(projectRoot: self.project.path).first,
                  let saved = store.load(summary.id, projectRoot: self.project.path) else { return false }
            return IDEAgentSavedTranscript.subagents(in: saved.host).first { $0.id == "A" }?.state == .cancelled
        }
        let summary = try XCTUnwrap(store.list(projectRoot: project.path).first)
        let restored = IDEAgentConversation(
            settings: conversation.settings, store: store) { _ in MockLLMClient(turns: []) }
        restored.host = host
        restored.load(try XCTUnwrap(store.load(summary.id, projectRoot: project.path)))
        XCTAssertEqual(restored.subagents.all.map(\.id), ["A", "B", "C"])
        XCTAssertEqual(restored.subagents.live.count, 0)
        XCTAssertFalse(restored.subagents.all.contains { restored.canStopSubagent($0) })
        XCTAssertFalse(restored.isAwaitingUser)
        XCTAssertEqual(restored.entries.filter { !$0.subagentIDs.isEmpty }.map(\.subagentIDs), [["A"], ["C"]])
        XCTAssertEqual(IDEAgentCommandLog.items(restored.subagents["A"]?.entries ?? []).map(\.line), ["swift test"])
        conversation.teardown()
        restored.teardown()
    }

    /// Losing the process takes the children's cards and Stop buttons with it.
    func testRestartingTheAgentLeavesNoLiveChild() async throws {
        let (conversation, _) = try externalConversation(store: nil)
        conversation.submit(text: "children please")
        await waitFor("a child asks") { !conversation.isRunning && conversation.isAwaitingUser }
        conversation.restartACP()
        XCTAssertEqual(conversation.subagents["A"]?.state, .unknown)
        XCTAssertEqual(conversation.subagents["B"]?.state, .unknown)
        XCTAssertEqual(conversation.subagents["B"]?.waiting.count, 0)
        XCTAssertEqual(conversation.subagents["C"]?.state, .failed, "what had ended keeps its ending")
        XCTAssertFalse(conversation.isAwaitingUser)
        XCTAssertFalse(conversation.subagents.all.contains { conversation.canStopSubagent($0) })
        conversation.teardown()
    }

    /// A child still working after the turn is saved with what it has done when the chat closes.
    func testClosingAChatSavesWhatALiveChildDid() async throws {
        let store = SessionStore(directory: project.appendingPathComponent("sessions"))
        let (conversation, _) = try externalConversation(store: store)
        conversation.submit(text: "children please")
        await waitFor("a child asks") { !conversation.isRunning && conversation.isAwaitingUser }
        conversation.handle(.subagent(id: "A", event: .assistantMessage("Found it after the turn")))
        conversation.teardown()

        let summary = try XCTUnwrap(store.list(projectRoot: project.path).first)
        let saved = IDEAgentSavedTranscript.subagents(
            in: try XCTUnwrap(store.load(summary.id, projectRoot: project.path)).host)
        XCTAssertTrue(saved.first { $0.id == "A" }?.entries.contains { $0.text == "Found it after the turn" } == true)
    }

    /// Losing the agent marks every child unconfirmed on the wire; one that had ended keeps its ending.
    func testALostConnectionKeepsTheEndingsItKnows() {
        var children = IDEAgentSubagents()
        func report(_ id: String, _ activity: SubagentSessionStatus.Activity, live: Bool) {
            children.note(SubagentSessionStatus(id: id, parentID: "root", activity: activity, isLive: live), root: nil)
        }
        report("done", .idle(stopReason: "end_turn", error: nil), live: true)
        report("busy", .running, live: true)
        report("done", .unknown, live: false)
        report("busy", .unknown, live: false)
        XCTAssertEqual(children["done"]?.state, .finished)
        XCTAssertEqual(children["busy"]?.state, .unknown)
    }

    /// Stop after the turn: a child that cannot be cancelled goes with the agent's process, and so does the
    /// command it had running.
    func testStopAfterTheTurnEndsEveryChildAndItsCommand() async throws {
        let (conversation, _) = try externalConversation(store: nil, arguments: "slow-command")
        conversation.submit(text: "children please")
        await waitFor("a child asks after the turn") { !conversation.isRunning && conversation.isAwaitingUser }
        XCTAssertTrue(
            (try? String(contentsOf: project.appendingPathComponent("agent.log"), encoding: .utf8))?
                .contains("child-command started") == true)
        XCTAssertEqual(conversation.lingeringSubagents.map(\.id), ["A", "B"])

        conversation.stop()
        XCTAssertTrue(conversation.isStoppingSubagents)
        await waitFor("everything stops") { !conversation.isStoppingSubagents }
        XCTAssertEqual(conversation.subagents["A"]?.state, .cancelled)
        XCTAssertEqual(conversation.subagents["B"]?.state, .cancelled)
        XCTAssertEqual(conversation.subagents["B"]?.waiting.count, 0)
        XCTAssertEqual(conversation.subagents["C"]?.state, .failed)
        XCTAssertFalse(conversation.isAwaitingUser)
        XCTAssertTrue(conversation.lingeringSubagents.isEmpty)
        XCTAssertTrue(conversation.entries.contains { $0.kind == .notice && $0.text.contains("process was closed") })
        try await Task.sleep(for: .seconds(4))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: project.appendingPathComponent("late.txt").path),
            "the child's command was still running")
        conversation.teardown()
    }

    /// Children that answer the cancel end on their own, and the agent keeps running.
    func testStopAfterTheTurnKeepsAnAgentWhoseChildrenCancel() async throws {
        let (conversation, _) = try externalConversation(store: nil, arguments: "polite")
        conversation.submit(text: "one child please")
        await waitFor("the child works after the turn") { !conversation.isRunning && !conversation.lingeringSubagents.isEmpty }
        conversation.stop()
        await waitFor("it stops") { !conversation.isStoppingSubagents }
        XCTAssertEqual(conversation.subagents["A"]?.state, .cancelled)
        XCTAssertEqual(conversation.entries.last?.text, "Stopped the subagents.")

        conversation.submit(text: "again")
        await waitFor("the next turn runs") { !conversation.isRunning && conversation.subagents["A"]?.state == .running }
        let log = try String(contentsOf: project.appendingPathComponent("agent.log"), encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "subagents=").count - 1, 1, "the same process answered:\n\(log)")
        conversation.teardown()
    }

    /// The report of a child can arrive before the call that links to it, or after.
    func testALinkedCallIsTheChildsRow() throws {
        let conversation = IDEAgentConversation(
            settings: IDEAgentSettings(defaults: UserDefaults(suiteName: "umbra.agent.tests.\(UUID().uuidString)")!,
                                       keyStore: IDEAgentMemoryKeyStore()),
            store: nil) { _ in MockLLMClient(turns: []) }
        let status = SubagentSessionStatus(
            id: "A", parentID: "root", title: "Reader", activity: .running, linkedCallID: "spawn", isLive: true)
        conversation.handle(.subagentSession(status))
        XCTAssertEqual(conversation.entries.map(\.kind), [.subagent])
        conversation.handle(.toolCallStarted(id: "spawn", name: "Start subagent"))
        XCTAssertEqual(conversation.entries.map(\.kind), [.toolCall(name: "Start subagent")])
        XCTAssertEqual(conversation.entries.first?.subagentIDs, ["A"])
        conversation.handle(.subagentSession(status))
        XCTAssertEqual(conversation.entries.count, 1)
        // A child may reuse its parent's call id; its card and its parent's stay apart.
        conversation.handle(.subagent(id: "A", event: .toolCallStarted(id: "spawn", name: "read_file")))
        conversation.handle(.subagent(id: "A", event: .toolCallFinished(id: "spawn", name: "read_file", output: ToolOutput("x"))))
        XCTAssertNil(conversation.entries.first?.output)
        XCTAssertEqual(conversation.subagents["A"]?.entries.count, 1)
        // The chat's run ending does not end a child that can carry on.
        conversation.handle(.runEnded(.completed))
        XCTAssertEqual(conversation.subagents["A"]?.state, .running)
    }

    private func externalConversation(store: SessionStore?, arguments: String = "") throws
        -> (IDEAgentConversation, CommandHost) {
        let script = project.appendingPathComponent("fake_subagents.py")
        try externalSubagentScript.write(to: script, atomically: true, encoding: .utf8)
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.agent.tests.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        settings.addACPAgent(
            name: "Subagent Script",
            commandLine: "/usr/bin/python3 \(script.path) \(project.appendingPathComponent("agent.log").path) \(arguments)")
        let definition = try XCTUnwrap(settings.acpAgents.first)
        settings.setACPAllowed(true, agentID: definition.id)
        let host = CommandHost(root: project)
        hosts.append(host)
        let conversation = IDEAgentConversation(
            settings: settings, store: store) { _ in MockLLMClient(turns: []) }
        conversation.host = host
        return (conversation, host)
    }

    private func taskEntry(_ controller: IDEAgentController) -> IDEAgentEntry? {
        controller.entries.first { entry in
            if case .toolCall(let name) = entry.kind, name == "task" { true } else { false }
        }
    }

    func testAChildCommandShowsAnApprovalCardLabelledWithItsAgent() async throws {
        let taskArgs = #"{"agent":"general","description":"say hi","prompt":"run echo hi"}"#
        let controller = makeController([
            .toolCalls((id: "t1", name: "task", arguments: taskArgs)),
            .toolCalls((id: "c1", name: "run_command", arguments: #"{"command":"echo hi","reason":"a test"}"#)),
            .text("the child ran it"),
            .text("done")
        ])
        controller.draft = "delegate it"
        controller.send()
        await waitFor("the child's approval card appears") { self.taskEntry(controller)?.approval != nil }

        let request = try XCTUnwrap(taskEntry(controller)?.approval)
        XCTAssertTrue(request.title.hasPrefix("[general]"), "labelled with the agent, got \(request.title)")
        XCTAssertEqual(request.command, "echo hi")

        controller.decide(callID: request.callID, .approve)
        await waitFor("the run finishes") { !controller.isRunning }
        let entry = try XCTUnwrap(taskEntry(controller))
        XCTAssertNil(entry.approval)
        XCTAssertEqual(entry.approvalOutcome, "Approved")
        XCTAssertTrue(entry.output?.text.contains("the child ran it") == true)
        XCTAssertEqual(controller.entries.last?.text, "done")
    }

    func testStoppingAChildLeavesTheParentRunning() async throws {
        let taskArgs = #"{"agent":"general","description":"slow job","prompt":"take your time","background":true}"#
        let slow = MockTurn(
            [.textDelta("s"), .textDelta("l"), .textDelta("o"), .textDelta("w"), .finished(.completed)],
            delayPerEvent: .milliseconds(300))
        let controller = makeReactiveController { request in
            let names = Set(request.tools.map(\.name))
            if !names.contains("task") {
                return slow
            }
            let hasOutput = request.items.contains { if case .toolOutput = $0 { true } else { false } }
            if hasOutput {
                return .text("final answer")
            }
            return .toolCalls((id: "t1", name: "task", arguments: taskArgs))
        }
        controller.draft = "start it in the background"
        controller.send()
        await waitFor("the background child starts") { self.taskEntry(controller)?.output != nil }
        await waitFor("the child stays visible in Activity after the launch returns") {
            controller.selected.runningChildren.contains { $0.description == "slow job" }
                && controller.selected.runningChildCalls["t1"] != nil
        }

        controller.stopSubagentCall(callID: "t1")
        await waitFor("the run finishes") { !controller.isRunning }
        XCTAssertTrue(controller.selected.runningChildren.isEmpty)
        XCTAssertEqual(controller.entries.last?.text, "final answer", "the parent carries on after its child stops")
        let child = try XCTUnwrap(controller.selected.subagents.all.first)
        XCTAssertEqual(child.title, "slow job")
        XCTAssertEqual(child.state, .cancelled)
        XCTAssertFalse(controller.selected.canStopSubagent(child))
        XCTAssertEqual(taskEntry(controller)?.subagentIDs, [child.id], "one row: the task card")
        XCTAssertFalse(controller.entries.contains { $0.kind == .subagent })
        XCTAssertFalse(
            controller.entries.contains { $0.text.contains("finished in the background") },
            "the stopped child files no report")
    }
}

/// Announces a child with a nested child and a failed one, ends its own turn, then has the nested
/// child ask for permission and write a file, and waits to be told to stop the first.
private let externalSubagentScript = #"""
import json, sys
log_path = sys.argv[1]
polite = "polite" in sys.argv[2:]
slow = "slow-command" in sys.argv[2:]
def log(line):
    with open(log_path, "a") as f: f.write(line + "\n")
def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
def update(session, value):
    send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":session,"update":value}})
def child(parent, identifier, **fields):
    value = {"sessionUpdate":"subagent_update","sessionId":identifier}
    value.update(fields)
    update(parent, value)
counter = [100]
def request(method, params):
    counter[0] += 1
    rid = "agent-%d" % counter[0]
    send({"jsonrpc":"2.0","id":rid,"method":method,"params":params})
    while True:
        line = sys.stdin.readline()
        if not line: raise SystemExit(0)
        msg = json.loads(line)
        if msg.get("id") == rid: return msg
cwd = ""
for line in sys.stdin:
    if not line.strip(): continue
    msg = json.loads(line)
    method = msg.get("method")
    if method == "initialize":
        log("subagents=%s" % ("subagents" in msg["params"].get("clientCapabilities",{})))
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[]}})
    elif method == "session/new":
        cwd = msg["params"].get("cwd","")
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"sessionId":"root"}})
    elif method == "session/cancel":
        target = msg["params"]["sessionId"]
        log("cancel " + target)
        child("root", target, state={"state":"idle","stopReason":"cancelled"})
    elif method == "session/prompt" and polite:
        child("root", "A", title="Polite helper", capabilities={"cancel":{}}, state={"state":"running"})
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"stopReason":"end_turn"}})
    elif method == "session/prompt":
        child("root", "A", title="Explore parser", description="Find the parser", capabilities={"cancel":{}}, state={"state":"running"})
        update("A", {"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Looking at the parser"}})
        \#(#"update("A", {"sessionUpdate":"tool_call","toolCallId":"t1","title":"run_terminal_command","kind":"execute","status":"pending","# +
            #""rawInput":{"command":"swift test"}})"#)
        update("A", {"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","rawOutput":"ok"})
        child("A", "B", title="Check the lexer", state={"state":"running"})
        child("root", "C", title="Broken helper", state={"state":"idle","error":{"code":-32000,"message":"out of tokens"}})
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"stopReason":"end_turn"}})
        if slow:
            created = request("terminal/create", {"sessionId":"B","command":"/bin/sh","args":["-c","sleep 3; echo late > late.txt"],"cwd":cwd})
            log("child-command " + ("started" if "result" in created else "refused"))
        \#(#"answer = request("session/request_permission", {"sessionId":"B","toolCall":{"toolCallId":"t1","title":"Run "# +
            #"command","rawInput":{"command":"git status"}},"options":[{"optionId":"allow-once","name":"Allow "# +
            #"once","kind":"allow_once"},{"optionId":"reject-once","name":"Reject","kind":"reject_once"}]})"#)
        option = answer.get("result",{}).get("outcome",{}).get("optionId")
        log("child-permission %s" % option)
        if option == "allow-once":
            request("fs/write_text_file", {"sessionId":"B","path":cwd + "/out.txt","content":"written by a child"})
            child("A", "B", state={"state":"idle","stopReason":"end_turn"})
"""#

/// Answers every request from a closure, so parent and child turns can share one client.
private final class ReactiveLLMClient: LLMClient, @unchecked Sendable {
    let providerID = "mock"
    let supportsDisabledToolChoice = false
    private let react: @Sendable (LLMRequest) -> MockTurn

    init(_ react: @escaping @Sendable (LLMRequest) -> MockTurn) { self.react = react }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        MockLLMClient(turns: [react(request)]).stream(request)
    }
}

// swiftlint:enable type_body_length
