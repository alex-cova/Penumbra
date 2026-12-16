import AgentKit
import Foundation
@testable import Umbra
import XCTest

@MainActor
private final class V2Host: IDEAgentHost {
    var agentProjectRoot: URL?
    init(root: URL?) { agentProjectRoot = root }
    func agentUnsavedBuffers() -> [String: String] { [:] }
    func agentEditorContext() -> String { "[Editor state]\n[End editor state]" }
    func agentProblems() -> [IDEAgentProblem] { [] }
    func agentReplaceText(relativePath: String, expecting: String, edits: [AgentTextEdit]) async throws {}
    func agentCreateFile(relativePath: String, contents: String) async throws {}
    func agentTrashFile(relativePath: String) async throws {}
    func agentShowDiff(relativePath: String, original: String?) {}
    func agentCommandEnvironment() async -> [String: String] { AgentCommandEnvironment.make(javaHome: nil) }
    func agentSaveBuffers(relativePaths: [String]) async {}
    var agentIsGradleProject: Bool { false }
    func agentRunGradle(tasks: [String], options: [String], timeout: TimeInterval) async -> IDEGradleRunOutcome { .notStarted("no") }
    func agentCancelGradle() {}
    func agentFreshProblems(relativePaths: [String]) async -> IDEAgentFreshProblems { IDEAgentFreshProblems() }
}

/// An agent process that speaks ACP v2 when asked for it and v1 otherwise (or always v1 with `<log>.mode` = `v1only`),
/// and logs what it was asked.
private let v2Script = #"""
import json, os, sys
log_path = sys.argv[1]
def log(msg):
    with open(log_path, "a") as f: f.write(msg + "\n")
def mode():
    try:
        with open(log_path + ".mode") as f: return f.read().strip()
    except OSError:
        return ""
def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
def update(update):
    send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":update}})
speaks_v2 = False
for line in sys.stdin:
    if not line.strip(): continue
    msg = json.loads(line)
    method = msg.get("method")
    params = msg.get("params") or {}
    if method: log(method)
    if method == "initialize":
        asked = params.get("protocolVersion")
        \#(#"log("init:%s;info:%s;clientInfo:%s;fs:%s" % (asked, "info" in params, "clientInfo" in params, "fs" in (params.get("capabilities") or "# +
            #"params.get("clientCapabilities") or {})))"#)
        if asked == 2 and mode() != "v1only":
            speaks_v2 = True
            \#(#"send({"jsonrpc":"2.0","id":msg["id"],"result":{"protocolVersion":2,"info":{"name":"v2agent","version":"1"},"authMethods":[],"# +
                #""capabilities":{"session":{"prompt":{},"mcp":{"stdio":{}}}}}})"#)
        else:
            \#(#"send({"jsonrpc":"2.0","id":msg["id"],"result":{"protocolVersion":1,"agentInfo":{"name":"v1agent","version":"1"},"# +
                #""agentCapabilities":{"loadSession":False},"authMethods":[]}})"#)
    elif method == "session/new":
        send({"jsonrpc":"2.0","id":msg["id"],"result":{"sessionId":"s1"}})
    elif method == "session/prompt":
        if speaks_v2:
            log("prompt:key=%s" % ("idempotencyKey" in params))
            send({"jsonrpc":"2.0","id":msg["id"],"result":{"messageId":"m1"}})
            update({"sessionUpdate":"state_update","state":"running"})
            update({"sessionUpdate":"agent_message","messageId":"a1","content":[{"type":"text","text":"Hello from v2"}]})
            update({"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"})
        else:
            update({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello from v1"}})
            send({"jsonrpc":"2.0","id":msg["id"],"result":{"stopReason":"end_turn"}})
    elif "id" in msg:
        send({"jsonrpc":"2.0","id":msg["id"],"error":{"code":-32601,"message":"unexpected"}})
"""#

/// P2.4: the per-agent "Use ACP v2 (preview)" switch, over a real process.
@MainActor
final class IDEACPV2ConversationTests: XCTestCase {
    /// The conversation holds its host weakly.
    private var hosts: [V2Host] = []

    private struct Project {
        var root: URL
        var script: URL
        var log: URL
    }

    private func makeProject() throws -> Project {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-acp-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("v2_agent.py")
        try v2Script.write(to: script, atomically: true, encoding: .utf8)
        return Project(root: root, script: script, log: root.appendingPathComponent("agent.log"))
    }

    private func makeConversation(root: URL, script: URL, log: URL, useV2: Bool) -> (IDEAgentConversation, IDEAgentSettings) {
        let defaults = UserDefaults(suiteName: "umbra.acp.v2.tests.\(UUID().uuidString)")!
        let settings = IDEAgentSettings(defaults: defaults, keyStore: IDEAgentMemoryKeyStore())
        settings.addACPAgent(name: "V2 Agent", commandLine: "/usr/bin/python3 \(script.path) \(log.path)")
        let id = settings.acpAgents[0].id
        settings.setACPAllowed(true, agentID: id)
        settings.setACPUsesV2(useV2, agentID: id)
        let conversation = IDEAgentConversation(settings: settings, store: nil) { _ in MockLLMClient(turns: []) }
        let host = V2Host(root: root)
        hosts.append(host)
        conversation.host = host
        return (conversation, settings)
    }

    private func send(_ conversation: IDEAgentConversation, _ text: String = "hi") async {
        let before = conversation.entries.filter { $0.kind == .assistant }.count
        conversation.submit(text: text)
        _ = await acpWaitUntil(15) { !conversation.isRunning && conversation.entries.filter { $0.kind == .assistant }.count > before }
    }

    private func assistantText(_ conversation: IDEAgentConversation) -> String {
        conversation.entries.filter { $0.kind == .assistant }.map(\.text).joined()
    }

    private func notices(_ conversation: IDEAgentConversation) -> [String] {
        conversation.entries.filter { $0.kind == .notice }.map(\.text)
    }

    private func logText(_ log: URL) -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }

    func testAnAgentRowIsV1UnlessTheUserTurnsV2On() async throws {
        let project = try makeProject()
        let root = project.root
        let script = project.script
        let log = project.log
        let (conversation, settings) = makeConversation(root: root, script: script, log: log, useV2: false)
        XCTAssertFalse(settings.acpAgents[0].useACPv2)
        await send(conversation)
        XCTAssertEqual(assistantText(conversation), "Hello from v1")
        XCTAssertTrue(logText(log).contains("init:1;info:False;clientInfo:True"), logText(log))
        XCTAssertFalse(notices(conversation).contains { $0.contains("ACP v2") })
        conversation.teardown()
    }

    func testAV2RowAsksForV2RunsATurnAndSaysWhatIsDifferent() async throws {
        let project = try makeProject()
        let root = project.root
        let script = project.script
        let log = project.log
        let (conversation, _) = makeConversation(root: root, script: script, log: log, useV2: true)
        await send(conversation)
        XCTAssertEqual(assistantText(conversation), "Hello from v2")
        let text = logText(log)
        XCTAssertTrue(text.contains("init:2;info:True;clientInfo:False;fs:False"), text)
        XCTAssertTrue(text.contains("prompt:key=True"), text)
        XCTAssertTrue(notices(conversation).contains { $0.contains("using ACP v2") }, "\(notices(conversation))")
        // The notice is said once.
        await send(conversation, "again")
        XCTAssertEqual(notices(conversation).filter { $0.contains("using ACP v2") }.count, 1)
        XCTAssertEqual(conversation.entries.filter { $0.kind == .error }.count, 0)
        conversation.teardown()
    }

    func testAnAgentThatOnlySpeaksV1IsServedAsV1AndTheChatSaysSo() async throws {
        let project = try makeProject()
        let root = project.root
        let script = project.script
        let log = project.log
        try "v1only".write(toFile: log.path + ".mode", atomically: true, encoding: .utf8)
        let (conversation, _) = makeConversation(root: root, script: script, log: log, useV2: true)
        await send(conversation)
        XCTAssertEqual(assistantText(conversation), "Hello from v1")
        XCTAssertTrue(notices(conversation).contains { $0.contains("did not offer ACP v2") }, "\(notices(conversation))")
        conversation.teardown()
    }

    func testTurningTheSwitchOnStartsANewProcessOnTheNextMessage() async throws {
        let project = try makeProject()
        let root = project.root
        let script = project.script
        let log = project.log
        let (conversation, settings) = makeConversation(root: root, script: script, log: log, useV2: false)
        await send(conversation)
        settings.setACPUsesV2(true, agentID: settings.acpAgents[0].id)
        await send(conversation, "second")
        let inits = logText(log).split(separator: "\n").filter { $0.hasPrefix("init:") }.map { String($0.prefix(6)) }
        XCTAssertEqual(inits, ["init:1", "init:2"], logText(log))
        XCTAssertTrue(assistantText(conversation).hasSuffix("Hello from v2"), assistantText(conversation))
        conversation.teardown()
    }

    func testTheConnectionTestReportsTheVersionTheAgentSpoke() async throws {
        let project = try makeProject()
        let root = project.root
        let script = project.script
        let log = project.log
        var definition = IDEACPDefinition(name: "V2 Agent", command: "/usr/bin/python3", args: [script.path, log.path])
        let environment = AgentCommandEnvironment.make(javaHome: nil)
        let v1 = await IDEACPConnectionTest.run(definition: definition, workingDirectory: root, environment: environment)
        if case .connected(let version, _, _) = v1 { XCTAssertEqual(version, 1) } else { XCTFail("\(v1)") }
        definition.useACPv2 = true
        let v2 = await IDEACPConnectionTest.run(definition: definition, workingDirectory: root, environment: environment)
        if case let .connected(version, name, _) = v2 {
            XCTAssertEqual(version, 2)
            XCTAssertEqual(name, "v2agent")
        } else { XCTFail("\(v2)") }
    }

    func testTheSwitchIsSavedWithTheRowAndAbsentWhenOff() throws {
        var definition = IDEACPDefinition(name: "A", command: "agent")
        let off = try JSONEncoder().encode(definition)
        XCTAssertFalse((String(bytes: off, encoding: .utf8) ?? "").contains("useACPv2"))
        XCTAssertFalse(try JSONDecoder().decode(IDEACPDefinition.self, from: off).useACPv2)
        definition.useACPv2 = true
        let on = try JSONEncoder().encode(definition)
        XCTAssertTrue(try JSONDecoder().decode(IDEACPDefinition.self, from: on).useACPv2)

        let defaults = UserDefaults(suiteName: "umbra.acp.v2.tests.\(UUID().uuidString)")!
        let settings = IDEAgentSettings(defaults: defaults, keyStore: IDEAgentMemoryKeyStore())
        settings.addACPAgent(name: "A", commandLine: "agent --acp")
        settings.setACPUsesV2(true, agentID: settings.acpAgents[0].id)
        let reloaded = IDEAgentSettings(defaults: defaults, keyStore: IDEAgentMemoryKeyStore())
        XCTAssertTrue(reloaded.acpAgents[0].useACPv2)
    }
}
