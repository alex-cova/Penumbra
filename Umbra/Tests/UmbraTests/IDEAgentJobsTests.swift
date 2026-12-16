import AgentKit
@testable import Umbra
import UmbraAgentSupport
import XCTest

@MainActor
final class IDEAgentJobsTests: XCTestCase, @unchecked Sendable {
    private var project = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    private var hosts: [CommandHost] = []

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            project = FileManager.default.temporaryDirectory
                .appendingPathComponent("agent-jobs-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            try? FileManager.default.removeItem(at: project)
        }
    }

    private func waitFor(_ message: String, timeout: Double = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: project.appendingPathComponent(name).path)
    }

    private func spec(_ command: String, environment: [String: String] = [:]) -> AgentCommandSpec {
        AgentCommandSpec(
            command: command, workingDirectory: project,
            environment: environment.merging(["PATH": "/usr/bin:/bin"]) { first, _ in first }, timeout: 30)
    }

    private func job(_ command: String, origin: IDEAgentJob.Origin = .you) -> IDEAgentJob {
        IDEAgentJob(origin: origin, command: command, directory: project.path)
    }

    private func makeSettings() -> IDEAgentSettings {
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.agent.tests.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        settings.saveAPIKey("sk-test")
        settings.acceptDisclosure()
        return settings
    }

    func testOutputStaysBounded() {
        let output = IDEAgentJobOutput()
        for index in 0..<40_000 { output.append("line \(index) é\n") }
        XCTAssertLessThan(output.text.utf8.count, IDEAgentJobOutput.limit + 100)
        XCTAssertTrue(output.text.hasPrefix("[Earlier output is not kept.]\n"))
        XCTAssertTrue(output.text.hasSuffix("line 39999 é\n"))
        XCTAssertFalse(output.text.contains("\u{FFFD}"), "the cut must not split a character")
        XCTAssertEqual(IDEAgentJobOutput("short").text, "short")
    }

    func testStoppingOneJobLeavesTheOtherRunning() async throws {
        let jobs = IDEAgentJobs()
        let first = job("first"), second = job("second")
        let firstRun = Task { try await jobs.run(spec("echo one; sleep 30; touch first-done"), as: first) }
        let secondRun = Task { try await jobs.run(spec("echo two; sleep 1; touch second-done"), as: second) }
        await waitFor("both run") { jobs.running.count == 2 && jobs[first.id]?.output.text == "one\n" }

        jobs.stop(first.id)
        let stopped = try await firstRun.value
        XCTAssertTrue(stopped.cancelled)
        XCTAssertEqual(jobs[first.id]?.ending, .stopped)
        XCTAssertNotNil(jobs[first.id]?.endedAt)
        XCTAssertEqual(jobs[second.id]?.isRunning, true)

        _ = try await secondRun.value
        XCTAssertEqual(jobs[second.id]?.ending, .exited(0))
        XCTAssertTrue(exists("second-done"))
        XCTAssertFalse(exists("first-done"))
    }

    func testASavedJobIsNeverReadBackAsRunningAndKeepsNoSecrets() throws {
        var running = job("serve", origin: .terminal)
        running.environment = ["TOKEN": "very-secret"]
        running.output = IDEAgentJobOutput(String(repeating: "x", count: 20_000))
        var finished = job("swift test")
        finished.ending = .exited(1)
        finished.endedAt = Date()

        let data = try XCTUnwrap(IDEAgentSavedTranscript.encode(
            entries: [], cost: nil, jobs: [running, finished].map(IDEAgentPersistedJob.init)))
        XCTAssertFalse((String(bytes: data, encoding: .utf8) ?? "").contains("very-secret"))
        let jobs = IDEAgentJobs()
        jobs.reset(to: IDEAgentSavedTranscript.jobs(in: data))

        XCTAssertEqual(jobs.all.map(\.ending), [.unknown, .exited(1)])
        XCTAssertFalse(jobs.hasRunning)
        XCTAssertEqual(jobs.all[0].output.text.count, IDEAgentPersistedJob.outputLimit)
        XCTAssertNotNil(jobs.all[0].cannotRerun, "what it ran with is gone")
        XCTAssertNil(jobs.all[1].cannotRerun)
    }

    func testTheLogJoinsJobsToTheirCardsAndListsTheRest() {
        var card = IDEAgentEntry(kind: .toolCall(name: "run_command"), text: #"{"command":"npm start"}"#, callID: "c1")
        card.output = ToolOutput("started")
        card.toolStartedAt = Date(timeIntervalSince1970: 100)
        card.toolFinishedAt = Date(timeIntervalSince1970: 101)
        var other = IDEAgentEntry(kind: .toolCall(name: "run_command"), text: #"{"command":"ls"}"#, callID: "c2")
        other.output = ToolOutput("files")

        // The same call id from an hour earlier is another command.
        var earlier = job("old", origin: .terminal)
        earlier.callID = "c1"
        earlier.startedAt = Date(timeIntervalSince1970: -3_600)
        earlier.endedAt = Date(timeIntervalSince1970: -3_599)
        earlier.ending = .exited(0)
        var server = job("npm start", origin: .terminal)
        server.callID = "c1"
        server.startedAt = Date(timeIntervalSince1970: 100)
        server.output = IDEAgentJobOutput("listening")

        let items = IDEAgentCommandLog.items([card, other], jobs: [earlier, server], isExternalAgent: true)
        XCTAssertEqual(items.map(\.line), ["old", "npm start", "ls"])
        let joined = items[1]
        XCTAssertEqual(joined.id, card.id)
        XCTAssertTrue(joined.isRunning, "the terminal outlived its call")
        XCTAssertTrue(joined.canStop)
        XCTAssertFalse(joined.canRerun)
        XCTAssertFalse(items[0].isInTranscript)
        XCTAssertTrue(items[0].canRerun)
        XCTAssertNil(items[2].jobID)
        XCTAssertEqual(items[2].note, IDEAgentCommandLog.reportedNote)
        XCTAssertFalse(items[2].canStop)
        XCTAssertNil(IDEAgentCommandLog.items([other]).first?.note, "a native chat's own history needs no label")
    }

    func testAUserCommandSurvivesSwitchingChatsAndRunsAgainWithoutTakingTheTurn() async throws {
        let host = CommandHost(root: project)
        hosts.append(host)
        let controller = IDEAgentController(settings: makeSettings()) { _ in MockLLMClient(turns: []) }
        controller.attach(host: host)
        let chat = controller.selected
        chat.runShell("sleep 1; echo ran >> runs.txt")
        await waitFor("it runs") { chat.jobs.hasRunning }
        controller.newConversation()
        XCTAssertNotEqual(controller.selected.id, chat.id)
        XCTAssertTrue(chat.jobs.hasRunning)
        await waitFor("it finishes in the background") { !chat.jobs.hasRunning && !chat.isRunning }
        let first = try XCTUnwrap(chat.jobs.all.first)
        XCTAssertEqual(first.ending, .exited(0))
        XCTAssertEqual(chat.commandItems.map(\.canRerun), [true])

        chat.rerunJob(first.id)
        await waitFor("the rerun starts") { chat.jobs.all.count == 2 }
        XCTAssertFalse(chat.isRunning, "a rerun leaves the chat free")
        await waitFor("the rerun finishes") { !chat.jobs.hasRunning }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("runs.txt"), encoding: .utf8), "ran\nran\n")
        XCTAssertEqual(chat.commandItems.map(\.isInTranscript), [true, false])
        controller.teardown()
    }

    func testOnlyOneTrailingAmpersandMeansBackground() {
        let background = IDEAgentConversation.backgroundCommand
        XCTAssertEqual(background("npm run dev &"), "npm run dev")
        XCTAssertEqual(background("npm run dev&"), "npm run dev")
        XCTAssertEqual(background("make && ./serve 2>&1 &"), "make && ./serve 2>&1")
        XCTAssertNil(background("npm test"))
        XCTAssertNil(background("make &&"))
        XCTAssertNil(background("make |&"))
        XCTAssertNil(background(#"echo \&"#))
        XCTAssertNil(background("&"))
    }

    func testABackgroundCommandLeavesTheChatFreeUntilStopped() async throws {
        let host = CommandHost(root: project)
        hosts.append(host)
        let controller = IDEAgentController(settings: makeSettings()) { _ in MockLLMClient(turns: []) }
        controller.attach(host: host)
        let chat = controller.selected
        chat.draft = "!echo serving; sleep 30 &"
        controller.submit()
        XCTAssertFalse(chat.isRunning)
        XCTAssertTrue(controller.isCommandsDrawerOpen)
        await waitFor("it serves") { chat.jobs.running.first?.output.text == "serving\n" }
        let item = try XCTUnwrap(chat.commandItems.last)
        XCTAssertEqual(item.line, "echo serving; sleep 30")
        XCTAssertTrue(item.canStop)
        chat.jobs.stop(try XCTUnwrap(item.jobID))
        await waitFor("it stops") { !chat.jobs.hasRunning }
        XCTAssertEqual(chat.jobs.all.first?.ending, .stopped)
        controller.teardown()
    }

    func testEmptyingAChatStopsItsJobs() async throws {
        let host = CommandHost(root: project)
        hosts.append(host)
        let conversation = IDEAgentConversation(settings: makeSettings(), store: nil) { _ in MockLLMClient(turns: []) }
        conversation.host = host
        conversation.runShell("sleep 3; touch late")
        await waitFor("it runs") { conversation.jobs.hasRunning }
        conversation.reset()
        XCTAssertTrue(conversation.jobs.all.isEmpty)
        try await Task.sleep(for: .seconds(4))
        XCTAssertFalse(exists("late"))
        conversation.teardown()
    }

    /// An agent leaves two commands running and ends its turn; only one of them has a card.
    func testTerminalsLeftRunningAreJobsThatCanBeStoppedOneByOne() async throws {
        let script = project.appendingPathComponent("fake_terminals.py")
        try terminalScript.write(to: script, atomically: true, encoding: .utf8)
        let settings = makeSettings()
        settings.addACPAgent(name: "Terminal Script", commandLine: "/usr/bin/python3 \(script.path)")
        let definition = try XCTUnwrap(settings.acpAgents.first)
        settings.setACPAllowed(true, agentID: definition.id)
        let host = CommandHost(root: project)
        hosts.append(host)
        let conversation = IDEAgentConversation(settings: settings, store: nil) { _ in MockLLMClient(turns: []) }
        conversation.host = host
        conversation.submit(text: "start the servers")
        await waitFor("the turn ends with both running") { !conversation.isRunning && conversation.jobs.running.count == 2 }
        await waitFor("output arrives") { conversation.jobs.all.allSatisfy { $0.output.text.contains("serving") } }

        let items = conversation.commandItems.filter { $0.jobID != nil }
        XCTAssertEqual(items.map(\.isInTranscript).sorted { $0 && !$1 }, [true, false])
        XCTAssertTrue(items.allSatisfy { $0.isRunning && $0.canStop }, "\(items)")
        XCTAssertEqual(conversation.jobs.all.map(\.prompt), ["start the servers", "start the servers"])
        let linked = try XCTUnwrap(conversation.jobs.all.first { $0.callID == "t1" })
        let unlinked = try XCTUnwrap(conversation.jobs.all.first { $0.callID == nil })

        conversation.jobs.stop(linked.id)
        await waitFor("one stops") { conversation.jobs[linked.id]?.ending == .stopped }
        XCTAssertEqual(conversation.jobs[unlinked.id]?.isRunning, true)

        conversation.teardown()
        await waitFor("closing the chat stops the rest") { !conversation.jobs.hasRunning }
    }
}

private let terminalScript = #"""
import json, sys
def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
def update(value):
    send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":value}})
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
def terminal():
    params = {"sessionId":"root","command":"/bin/sh","args":["-c","echo serving; sleep 30"]}
    return request("terminal/create", params)["result"]["terminalId"]
for line in sys.stdin:
    if not line.strip(): continue
    msg = json.loads(line)
    method = msg.get("method")
    if method == "initialize":
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[]}})
    elif method == "session/new":
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"sessionId":"root"}})
    elif method == "session/prompt":
        first = terminal()
        update({"sessionUpdate":"tool_call","toolCallId":"t1","title":"sleep 30","kind":"execute","status":"in_progress",
                "rawInput":{"command":"sleep 30"},"content":[{"type":"terminal","terminalId":first}]})
        update({"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"})
        terminal()
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"stopReason":"end_turn"}})
"""#
