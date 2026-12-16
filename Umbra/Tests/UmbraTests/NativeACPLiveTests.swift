import AgentKit
import Foundation
@testable import Umbra
import XCTest

@MainActor
private final class LiveNativeHost: IDEAgentHost {
    var agentProjectRoot: URL?
    let environment: [String: String]
    init(root: URL?, environment: [String: String]) { agentProjectRoot = root; self.environment = environment }
    func agentUnsavedBuffers() -> [String: String] { [:] }
    func agentEditorContext() -> String { "[Editor state]\n[End editor state]" }
    func agentProblems() -> [IDEAgentProblem] { [] }
    func agentReplaceText(relativePath: String, expecting: String, edits: [AgentTextEdit]) async throws {}
    func agentCreateFile(relativePath: String, contents: String) async throws {}
    func agentTrashFile(relativePath: String) async throws {}
    func agentShowDiff(relativePath: String, original: String?) {}
    func agentCommandEnvironment() async -> [String: String] { environment }
    func agentSaveBuffers(relativePaths: [String]) async {}
    var agentIsGradleProject: Bool { false }
    func agentRunGradle(tasks: [String], options: [String], timeout: TimeInterval) async -> IDEGradleRunOutcome { .notStarted("no") }
    func agentCancelGradle() {}
    func agentFreshProblems(relativePaths: [String]) async -> IDEAgentFreshProblems { IDEAgentFreshProblems() }
}

/// The real Kiro, Cursor and Muse CLIs, found the way Umbra finds them (login `PATH` plus the
/// installers' folders, Cursor's identity check). Opt-in:
///
/// - `UMBRA_LIVE_ACP_NATIVE=1`: `initialize` and `session/new` in a temporary folder. Free: no prompt
///   is sent. Passes on a verified state, "connected" or "authentication required".
/// - `UMBRA_LIVE_ACP_NATIVE_PROMPT=1` as well: one short prompt per signed-in agent through a real
///   chat, in Plan mode. This uses the provider account and may count against its quota.
///
/// A CLI that is not installed is skipped by name, never reported as passing.
@MainActor
final class NativeACPLiveTests: XCTestCase, @unchecked Sendable {
    private static let env = ProcessInfo.processInfo.environment

    override func setUp() async throws {
        try await MainActor.run {
            try XCTSkipUnless(Self.env["UMBRA_LIVE_ACP_NATIVE"] == "1",
                              "Starts the real Kiro, Cursor and Muse CLIs; set UMBRA_LIVE_ACP_NATIVE=1 to run")
        }
    }

    private func environment() async -> [String: String] {
        AgentCommandEnvironment.make(javaHome: nil, loginPath: await IDELoginShellPath.shared.entries())
    }

    private func launch(_ presetID: String, environment: [String: String]) throws -> (IDEACPDefinition, IDEACPResolvedLaunch) {
        let preset = try XCTUnwrap(IDEACPRegistry.preset(id: presetID))
        let definition = IDEACPDefinition(
            name: preset.name, command: preset.recordedLauncher.command, args: preset.recordedLauncher.args,
            presetID: presetID, launchMode: .auto)
        switch IDEACPLaunchResolver.resolve(
            definition: definition, entry: definition.adapterEntry, active: nil, pathValue: environment["PATH"] ?? "") {
        case .launch(let launch):
            return (definition, launch)
        case .unavailable(let reason):
            throw XCTSkip("\(preset.name): \(reason.message)")
        }
    }

    private func handshake(_ presetID: String) async throws {
        let environment = await environment()
        let (definition, launch) = try launch(presetID, environment: environment)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-native-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let phase = await IDEACPConnectionTest.run(
            definition: definition, launch: launch, workingDirectory: folder, environment: environment,
            leases: nil, timeout: .seconds(60))
        print("NATIVE-ACP \(presetID) \(launch.executable) → \(phase)")
        switch phase {
        case .connected(let version, _, _):
            XCTAssertEqual(version, 1)
        case .authenticationRequired:
            break
        case .running, .failed:
            XCTFail("\(presetID): \(phase)")
        }
    }

    func testKiroHandshake() async throws { try await handshake("kiro") }
    func testCursorHandshake() async throws { try await handshake("cursor") }
    func testMuseHandshake() async throws { try await handshake("muse") }
    func testAntigravityHandshake() async throws { try await handshake("antigravity") }
    func testCopilotHandshake() async throws { try await handshake("copilot") }
    func testOpenCodeHandshake() async throws { try await handshake("opencode") }
    func testKimiHandshake() async throws { try await handshake("kimi") }
    func testQwenHandshake() async throws { try await handshake("qwen") }
    func testGrokHandshake() async throws { try await handshake("grok") }

    private func prompt(_ presetID: String) async throws {
        try XCTSkipUnless(Self.env["UMBRA_LIVE_ACP_NATIVE_PROMPT"] == "1",
                          "Sends a prompt on the provider account; set UMBRA_LIVE_ACP_NATIVE_PROMPT=1 to run")
        let environment = await environment()
        _ = try launch(presetID, environment: environment)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-native-live-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "umbra.acp.native.live.\(UUID().uuidString)")!, keyStore: IDEAgentMemoryKeyStore())
        let row = settings.materializePreset(try XCTUnwrap(IDEACPRegistry.preset(id: presetID)))
        settings.setACPAllowed(true, agentID: row.id)
        settings.acpActiveAgentID = row.id
        let host = LiveNativeHost(root: root, environment: environment)
        let chat = IDEAgentConversation(settings: settings, store: nil) { _ in MockLLMClient(turns: []) }
        chat.host = host
        defer { chat.teardown() }
        chat.setMode(.plan)
        chat.submit(text: "Reply with the single word READY and nothing else. Do not use any tools.")
        let done = await acpWaitUntil(180) { !chat.isRunning && chat.entries.contains { $0.kind == .assistant || $0.kind == .error } }
        let transcript = chat.entries.map { "\($0.kind):\($0.text.prefix(200))" }.joined(separator: " | ")
        print("NATIVE-ACP-PROMPT \(presetID) \(chat.acpLiveState) models=\(chat.acpAvailableModels.count) modes=\(chat.acpAvailableModes.map(\.id)) options=\(chat.acpConfigOptions.map(\.id)) :: \(transcript)")
        XCTAssertTrue(done, transcript)
        if case .authenticationRequired = chat.acpLiveState { throw XCTSkip("\(presetID) is signed out: \(transcript)") }
        let reply = chat.entries.filter { $0.kind == .assistant }.map(\.text).joined()
        XCTAssertTrue(reply.uppercased().contains("READY"), transcript)
    }

    func testKiroPrompt() async throws { try await prompt("kiro") }
    func testCursorPrompt() async throws { try await prompt("cursor") }
    func testMusePrompt() async throws { try await prompt("muse") }
    func testAntigravityPrompt() async throws { try await prompt("antigravity") }
    func testCopilotPrompt() async throws { try await prompt("copilot") }
    func testOpenCodePrompt() async throws { try await prompt("opencode") }
    func testKimiPrompt() async throws { try await prompt("kimi") }
    func testQwenPrompt() async throws { try await prompt("qwen") }
    func testGrokPrompt() async throws { try await prompt("grok") }
}

extension NativeACPLiveTests {
    /// No prompt, login or settings change. Log capability names and outcomes only, never remote
    /// session IDs, titles, credentials or transcripts. Use only sessions created by this test.
    func testProviderInventory() async throws {
        try XCTSkipUnless(Self.env["UMBRA_ACP_INVENTORY"] == "1", "Opt in to remote session checks")
        let env = await environment()
        let store = IDEACPAdapterStore(root: IDEACPAdapterStore.defaultRoot)
        for preset in IDEACPRegistry.presets {
            try await inventory(preset, env: env, store: store)
        }
    }

    private func inventory(_ preset: IDEACPPreset, env: [String: String], store: IDEACPAdapterStore) async throws {
        let definition = IDEACPDefinition(
            name: preset.name, command: preset.recordedLauncher.command,
            args: preset.recordedLauncher.args, presetID: preset.id, launchMode: .auto)
        let active = definition.adapterEntry.flatMap { store.activeInstall($0.id) }
        guard case .launch(let launch) = IDEACPLaunchResolver.resolve(
            definition: definition, entry: definition.adapterEntry, active: active, pathValue: env["PATH"] ?? "")
        else { print("Inventory \(preset.id) unavailable"); return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-audit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func open() -> (IDEACPTransport, ACPClientSession) {
            let transport = IDEACPTransport(definition: definition, launch: launch, workingDirectory: root,
                                            environment: env, leases: .shared)
            return (transport, ACPClientSession(
                transport: transport, cwd: root.path, requestTimeout: .seconds(30),
                authenticationPolicy: .userInitiated, supportsSubagents: true))
        }
        let (transport, session) = open()
        var fields = ["Inventory", preset.id]
        do {
            let hello = try await session.connect()
            let caps = hello.agentCapabilities
            fields += ["auth=\(hello.authMethods.count)", "list=\(caps.supportsList)", "load=\(caps.loadSession)",
                       "resume=\(caps.supportsResume)", "fork=\(caps.advertisesFork)"]
            let id = try await session.newSession()
            fields += ["new=ok", "models=\(await session.modelState?.availableModels.count ?? 0)",
                       "modes=\(await session.modeState?.availableModes.count ?? 0)",
                       "options=\(await session.configOptions.map(\.id).joined(separator: ","))"]
            if caps.supportsList {
                let page = try? await session.listSessions(cwd: root.path)
                fields.append(page?["sessions"]?.arrayValue == nil ? "list-failed" : "list-ok")
            }
            await session.close()
            await transport.waitForExit()
            for method in ["load", "resume"] where method == "load" ? caps.loadSession : caps.supportsResume {
                let (other, client) = open()
                do {
                    let restored = method == "load"
                        ? try await client.loadSession(id: id) : try await client.resumeSession(id: id)
                    fields.append(method + (restored == id ? "-ok" : "-changed-id"))
                } catch { fields.append(method + "-failed") }
                await client.close()
                await other.waitForExit()
            }
        } catch {
            fields.append(IDEACPAuth.isAuthenticationFailure(error) ? "login-required" : "startup-failed")
            await session.close()
            await transport.waitForExit()
        }
        print(fields.joined(separator: " "))
    }
}
