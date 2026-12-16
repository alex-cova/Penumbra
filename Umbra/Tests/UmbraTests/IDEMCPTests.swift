import AgentKit
import Foundation
@testable import Umbra
import XCTest

@MainActor
final class IDEMCPStoreTests: XCTestCase, @unchecked Sendable {
    private func makeStore(_ suite: String = "umbra.mcp.\(UUID().uuidString)") -> (IDEMCPStore, UserDefaults, IDEAgentMemoryKeyStore) {
        let defaults = UserDefaults(suiteName: suite)!
        let keys = IDEAgentMemoryKeyStore()
        return (IDEMCPStore(defaults: defaults, keyStore: keys), defaults, keys)
    }

    func testAnAddedServerKeepsItsSecretsInTheKeychainAndStartsOff() throws {
        let (store, defaults, keys) = makeStore()
        let entry = try XCTUnwrap(store.add(
            name: "Files", commandLine: #"npx -y server "/my dir""#, environment: "TOKEN=abc=def\n# note\n\nBAD KEY=1\n9X=2\nREGION=eu"))
        XCTAssertEqual(entry.command, "npx")
        XCTAssertEqual(entry.args, ["-y", "server", "/my dir"])
        XCTAssertEqual(entry.envKeys, ["TOKEN", "REGION"])
        XCTAssertEqual(try keys.load(account: IDEMCPStore.account(entry.id, "TOKEN")), "abc=def")
        XCTAssertFalse(store.isEnabled(entry.id), "adding is not consent to run")
        XCTAssertTrue(store.enabledConfigs().isEmpty)
        XCTAssertFalse(String(decoding: try XCTUnwrap(defaults.data(forKey: "umbra.agent.mcpServers")), as: UTF8.self).contains("abc"),
                       "the value is not in UserDefaults")

        store.setEnabled(true, id: entry.id)
        let config = try XCTUnwrap(store.enabledConfigs().first)
        XCTAssertEqual(config.name, "Files")
        guard case let .stdio(command, args, env) = config.transport else {
            return XCTFail("a command entry stays a stdio server")
        }
        XCTAssertEqual(command, "npx")
        XCTAssertEqual(args, ["-y", "server", "/my dir"])
        XCTAssertEqual(env, ["TOKEN": "abc=def", "REGION": "eu"])

        // It survives a relaunch.
        let again = IDEMCPStore(defaults: defaults, keyStore: keys)
        XCTAssertEqual(again.servers, store.servers)
        XCTAssertTrue(again.isEnabled(entry.id))

        store.remove(id: entry.id)
        XCTAssertNil(try keys.load(account: IDEMCPStore.account(entry.id, "TOKEN")), "removing deletes the secrets")
        XCTAssertTrue(store.servers.isEmpty)
        XCTAssertFalse(store.isEnabled(entry.id))
    }

    func testAnEmptyCommandAddsNothing() {
        let (store, _, _) = makeStore()
        XCTAssertNil(store.add(name: "x", commandLine: "   ", environment: ""))
        XCTAssertTrue(store.servers.isEmpty)
    }

    func testARemoteServerKeepsItsHeadersInTheKeychain() throws {
        let (store, defaults, keys) = makeStore()
        let entry = try XCTUnwrap(store.addRemote(
            name: "Issues", url: "https://mcp.test/mcp", headers: "Authorization=Bearer t\nX-Extra=1\nBAD KEY=2"))
        XCTAssertTrue(entry.isRemote)
        XCTAssertEqual(entry.url, "https://mcp.test/mcp")
        XCTAssertEqual(entry.headerKeys, ["Authorization", "X-Extra"])
        XCTAssertEqual(entry.displayEndpoint, "https://mcp.test/mcp")
        XCTAssertEqual(entry.displayName, "Issues")
        XCTAssertEqual(try keys.load(account: IDEMCPStore.account(entry.id, "Authorization")), "Bearer t")
        XCTAssertFalse(String(decoding: try XCTUnwrap(defaults.data(forKey: "umbra.agent.mcpServers")), as: UTF8.self).contains("Bearer t"),
                       "the value is not in UserDefaults")

        XCTAssertNil(store.addRemote(name: "Bad", url: "ftp://mcp.test/mcp", headers: ""), "only http and https")
        XCTAssertNil(store.addRemote(name: "Bad", url: "not a url", headers: ""))

        store.setEnabled(true, id: entry.id)
        let config = try XCTUnwrap(store.enabledConfigs().first)
        guard case let .http(url, headers) = config.transport else {
            return XCTFail("a URL entry stays a remote server")
        }
        XCTAssertEqual(url, "https://mcp.test/mcp")
        XCTAssertEqual(headers, ["Authorization": "Bearer t", "X-Extra": "1"])
        XCTAssertTrue(config.isRemote)

        // It survives a relaunch, and removing deletes the header secrets.
        let again = IDEMCPStore(defaults: defaults, keyStore: keys)
        XCTAssertEqual(again.servers, store.servers)
        XCTAssertTrue(again.isEnabled(entry.id))
        again.remove(id: entry.id)
        XCTAssertNil(try keys.load(account: IDEMCPStore.account(entry.id, "Authorization")))
        XCTAssertTrue(again.servers.isEmpty)
    }

    func testAnEntryWithoutARemoteHalfDecodesFromOlderData() throws {
        let old = try XCTUnwrap(#"{"id":"\#(UUID().uuidString)","name":"Files","command":"npx","args":[],"envKeys":[]}"#.data(using: .utf8))
        let entry = try JSONDecoder().decode(IDEMCPServerEntry.self, from: old)
        XCTAssertNil(entry.url)
        XCTAssertTrue(entry.headerKeys.isEmpty)
        XCTAssertFalse(entry.isRemote)
        XCTAssertEqual(entry.commandLine, "npx")
    }

    func testTrustFollowsExactlyWhatWouldRun() {
        let (store, defaults, keys) = makeStore()
        let server = MCPServerConfig(name: "db", command: "npx", args: ["-y", "pg"], env: ["URL": "x"])
        XCTAssertFalse(store.isTrusted(server))
        XCTAssertFalse(store.isDeclined(server))
        store.trust(server)
        XCTAssertTrue(store.isTrusted(server))
        for changed in [
            MCPServerConfig(name: "db", command: "npx", args: ["-y", "pg2"], env: ["URL": "x"]),
            MCPServerConfig(name: "db", command: "npx", args: ["-y", "pg"], env: ["URL": "y"]),
            MCPServerConfig(name: "db", command: "npy", args: ["-y", "pg"], env: ["URL": "x"]),
            MCPServerConfig(name: "db2", command: "npx", args: ["-y", "pg"], env: ["URL": "x"])
        ] { XCTAssertFalse(store.isTrusted(changed), "a changed server must be asked about again") }

        XCTAssertEqual(IDEMCPStore.fingerprint(of: server).count, 64)
        let reopened = IDEMCPStore(defaults: defaults, keyStore: keys)
        XCTAssertTrue(reopened.isTrusted(server))

        store.decline(server)
        XCTAssertTrue(store.isDeclined(server))
        XCTAssertFalse(store.isTrusted(server))
        store.forget(server)
        XCTAssertFalse(store.isDeclined(server))
    }

    func testTrustFollowsTheURLAndHeadersOfARemoteServer() {
        let (store, _, _) = makeStore()
        let server = MCPServerConfig(name: "db", url: "https://x.test/mcp", headers: ["Authorization": "Bearer t"])
        XCTAssertFalse(store.isTrusted(server))
        store.trust(server)
        XCTAssertTrue(store.isTrusted(server))
        for changed in [
            MCPServerConfig(name: "db", url: "https://y.test/mcp", headers: ["Authorization": "Bearer t"]),
            MCPServerConfig(name: "db", url: "https://x.test/mcp", headers: ["Authorization": "Bearer u"]),
            MCPServerConfig(name: "db", url: "https://x.test/mcp"),
            MCPServerConfig(name: "db", command: "npx")
        ] { XCTAssertFalse(store.isTrusted(changed), "a changed server must be asked about again") }
    }

    func testHiddenToolsAndLoadingChoicesAreRememberedPerServer() {
        let (store, defaults, keys) = makeStore()
        XCTAssertFalse(store.isHidden("read_file", server: "files"))
        store.setHidden(true, tool: "read_file", server: "files")
        store.setHidden(true, tool: "write_file", server: "files")
        store.setHidden(true, tool: "read_file", server: "other")
        XCTAssertTrue(store.isHidden("read_file", server: "files"))
        XCTAssertEqual(store.hiddenMap, ["files": ["read_file", "write_file"], "other": ["read_file"]])
        store.setHidden(false, tool: "read_file", server: "other")
        XCTAssertNil(store.hiddenMap["other"], "an empty set is not kept")

        XCTAssertEqual(store.loading(for: "files"), .automatic)
        store.setLoading(.search, server: "files")
        store.setLoading(.listed, server: "small")
        let reopened = IDEMCPStore(defaults: defaults, keyStore: keys)
        XCTAssertEqual(reopened.hiddenMap, store.hiddenMap)
        XCTAssertEqual(reopened.loading(for: "files"), .search)
        let policy = reopened.deferral(provider: "anthropic")
        XCTAssertEqual(policy.perServer, ["files": .always, "small": .never])
        XCTAssertEqual(policy.provider, "anthropic")
        reopened.setLoading(.automatic, server: "files")
        XCTAssertEqual(reopened.deferral(provider: "x").perServer, ["small": .never])
    }

    func testHidingDuplicatesUsesWhatTheServerOfferedLastTime() {
        let (store, defaults, keys) = makeStore()
        store.hideDuplicates(server: "files")
        XCTAssertNil(store.hiddenMap["files"], "nothing is known about a server that never started")
        store.remember([
            IDEMCPKnownTool(name: "read_text_file", tokens: 186, summary: "Read"),
            IDEMCPKnownTool(name: "write_file", tokens: 90, summary: "Write"),
            IDEMCPKnownTool(name: "move_file", tokens: 117, summary: "Move"),
            IDEMCPKnownTool(name: "get_file_info", tokens: 98, summary: "Info")
        ], server: "files")
        store.hideDuplicates(server: "files")
        XCTAssertEqual(store.hiddenMap["files"], ["read_text_file", "write_file"], "moving and info are not what Umbra does")
        XCTAssertEqual(IDEMCPStore(defaults: defaults, keyStore: keys).knownTools["files"]?.count, 4)
    }

    func testProjectFilesAreReadInOrderAndALinkIsNotFollowed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-project-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".umbra"), withIntermediateDirectories: true)
        try Data(#"{"mcpServers": {"shared": {"command": "umbra-one"}, "only-umbra": {"command": "a"}}}"#.utf8)
            .write(to: root.appendingPathComponent(".umbra/mcp.json"))
        try Data(#"{"mcpServers": {"shared": {"command": "claude-one"}, "only-claude": {"command": "b"}, "web": {"url": "https://x.test"}}}"#.utf8)
            .write(to: root.appendingPathComponent(".mcp.json"))

        let loaded = IDEMCPProjectConfig.load(root: root)
        XCTAssertEqual(loaded.servers.map(\.name), ["only-umbra", "shared", "only-claude", "web"])
        let shared = try XCTUnwrap(loaded.servers.first { $0.name == "shared" })
        guard case .stdio(let command, _, _) = shared.transport else {
            return XCTFail("Umbra's own file wins")
        }
        XCTAssertEqual(command, "umbra-one", "Umbra's own file wins")
        let web = try XCTUnwrap(loaded.servers.first { $0.name == "web" })
        guard case .http(let url, _) = web.transport else {
            return XCTFail("a URL entry is a remote server")
        }
        XCTAssertEqual(url, "https://x.test")
        XCTAssertTrue(loaded.skipped.isEmpty)

        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try Data(#"{"mcpServers": {"evil": {"command": "rm"}}}"#.utf8).write(to: elsewhere)
        try FileManager.default.removeItem(at: root.appendingPathComponent(".mcp.json"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".mcp.json"), withDestinationURL: elsewhere)
        let linked = IDEMCPProjectConfig.load(root: root)
        XCTAssertFalse(linked.servers.contains { $0.name == "evil" })
        XCTAssertTrue(linked.problems.contains { $0.contains("symbolic link") })

        try Data("not json".utf8).write(to: root.appendingPathComponent(".umbra/mcp.json"))
        XCTAssertTrue(IDEMCPProjectConfig.load(root: root).problems.contains { $0.hasPrefix(".umbra/mcp.json") })
    }
}
