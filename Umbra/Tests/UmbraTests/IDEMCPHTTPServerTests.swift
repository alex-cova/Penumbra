import Foundation
import MCP
@testable import Umbra
import UmbraMCPSupport
import XCTest

final class IDEMCPHTTPServerTests: XCTestCase {
    private func makeServer(
        token: String = "test-secret-token-12345",
        permissions: IDEMCPServerPermissions = IDEMCPServerPermissions()
    ) async throws -> (IDEMCPHTTPServer, FakeMCPWorkspaceProvider) {
        let provider = await MainActor.run { FakeMCPWorkspaceProvider() }
        let server = try await IDEMCPHTTPServer.start(
            requestedPort: 0,
            token: token,
            permissions: permissions,
            provider: provider
        )
        return (server, provider)
    }

    func testBearerAuthOriginValidationBodyCapAndServerCard() async throws {
        let token = try UmbraMCPDiscoveryStore.generateToken()
        let (server, _) = try await makeServer(token: token)
        defer { Task { await server.stop() } }

        let endpointURL = URL(string: server.endpointURLString)!
        let cardURL = URL(string: "http://127.0.0.1:\(server.port)\(UmbraMCPConstants.serverCardPath)")!

        // 1. Server Card (SEP-2127) is readable without auth and contains no secret token.
        let (cardData, cardResp) = try await URLSession.shared.data(from: cardURL)
        let cardHTTP = try XCTUnwrap(cardResp as? HTTPURLResponse)
        XCTAssertEqual(cardHTTP.statusCode, 200)
        let cardText = String(decoding: cardData, as: UTF8.self)
        XCTAssertTrue(cardText.contains(UmbraMCPConstants.serverName))
        XCTAssertFalse(cardText.contains(token), "Server card must never leak the Bearer token")

        // 2. Missing Authorization header -> 401.
        var unauthRequest = URLRequest(url: endpointURL)
        unauthRequest.httpMethod = "POST"
        unauthRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unauthRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        unauthRequest.setValue(Version.v2026_07_28, forHTTPHeaderField: "MCP-Protocol-Version")
        unauthRequest.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}".utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthRequest)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Wrong Bearer token -> 401.
        var wrongTokenRequest = unauthRequest
        wrongTokenRequest.setValue("Bearer wrong-token", forHTTPHeaderField: "Authorization")
        let (_, wrongResp) = try await URLSession.shared.data(for: wrongTokenRequest)
        XCTAssertEqual((wrongResp as? HTTPURLResponse)?.statusCode, 401)

        // 4. Evil Origin header -> 403 (DNS rebinding / CSRF blocked before auth).
        var evilOriginRequest = unauthRequest
        evilOriginRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        evilOriginRequest.setValue("https://evil.example.com", forHTTPHeaderField: "Origin")
        let (_, originResp) = try await URLSession.shared.data(for: evilOriginRequest)
        XCTAssertEqual((originResp as? HTTPURLResponse)?.statusCode, 403)

        // 4b. Non-localhost Host header -> 421 Misdirected Request (DNS rebinding check via router directly).
        let evilHostResponse = await server.router.handle(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "evil.example.com",
                    "Authorization": "Bearer \(token)",
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                    "MCP-Protocol-Version": Version.v2026_07_28,
                ],
                body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}".utf8),
                path: UmbraMCPConstants.endpointPath
            )
        )
        XCTAssertEqual(evilHostResponse.statusCode, 421)

        // 5. Request body > 4 MiB -> 413 Payload Too Large.
        var oversizedRequest = unauthRequest
        oversizedRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        oversizedRequest.httpBody = Data(repeating: 0x61, count: IDEMCPHTTPServer.maxBodySize + 1024)
        let (_, oversizedResp) = try await URLSession.shared.data(for: oversizedRequest)
        XCTAssertEqual((oversizedResp as? HTTPURLResponse)?.statusCode, 413)
        await server.stop()
    }

    func testDualEraRoutingDeleteSessionCleanupAndTokenRotation() async throws {
        let initialToken = try UmbraMCPDiscoveryStore.generateToken()
        let (server, provider) = try await makeServer(token: initialToken)
        defer { Task { await server.stop() } }

        let endpointURL = URL(string: server.endpointURLString)!

        // A) 2026-07-28 stateless client over HTTPClientTransport.
        let statelessTransport = HTTPClientTransport(
            endpoint: endpointURL,
            opensStandaloneStream: false,
            protocolVersion: Version.v2026_07_28,
            requestModifier: { request in
                request.setValue("Bearer \(initialToken)", forHTTPHeaderField: "Authorization")
                request.setValue("ws-main", forHTTPHeaderField: UmbraMCPConstants.workspaceHeader)
            }
        )
        let statelessClient = Client(
            name: "stateless-http-test",
            version: "1.0.0",
            configuration: .init(protocolMode: .stateless(version: Version.v2026_07_28))
        )
        _ = try await statelessClient.connect(transport: statelessTransport)
        let statelessTools = try await statelessClient.listTools()
        XCTAssertTrue(statelessTools.tools.contains(where: { $0.name == "list_workspaces" }))

        // Calling get_editor_state without explicit `workspace` arg picks up `X-Umbra-Workspace`.
        let stateResult = try await statelessClient.callTool(name: "get_editor_state")
        XCTAssertFalse(stateResult.isError)
        let recordedHint = await MainActor.run { provider.lastWorkspaceHint }
        XCTAssertEqual(recordedHint, "ws-main")
        await statelessClient.disconnect()

        // B) 2025-11-25 handshake stateful client on the SAME `/mcp` endpoint.
        let statefulTransport = HTTPClientTransport(
            endpoint: endpointURL,
            opensStandaloneStream: true,
            protocolVersion: Version.latestHandshake,
            requestModifier: { request in
                request.setValue("Bearer \(initialToken)", forHTTPHeaderField: "Authorization")
            }
        )
        let statefulClient = Client(
            name: "stateful-http-test",
            version: "1.0.0",
            configuration: .init(protocolMode: .handshake)
        )
        _ = try await statefulClient.connect(transport: statefulTransport)
        let sessionID = await statefulTransport.sessionID
        XCTAssertNotNil(sessionID)

        let activeCount = await server.router.sessionCount()
        XCTAssertEqual(activeCount, 1)

        let handshakeTools = try await statefulClient.listTools()
        XCTAssertTrue(handshakeTools.tools.contains(where: { $0.name == "get_diagnostics" }))

        // Explicit DELETE tears down the session cleanly.
        var deleteRequest = URLRequest(url: endpointURL)
        deleteRequest.httpMethod = "DELETE"
        deleteRequest.setValue("Bearer \(initialToken)", forHTTPHeaderField: "Authorization")
        deleteRequest.setValue(sessionID!, forHTTPHeaderField: "Mcp-Session-Id")
        deleteRequest.setValue(Version.latestHandshake, forHTTPHeaderField: "MCP-Protocol-Version")
        let (_, deleteResp) = try await URLSession.shared.data(for: deleteRequest)
        XCTAssertEqual((deleteResp as? HTTPURLResponse)?.statusCode, 200)

        let countAfterDelete = await server.router.sessionCount()
        XCTAssertEqual(countAfterDelete, 0)
        await statefulClient.disconnect()

        // C) Token rotation invalidates old token and allows new token.
        let rotatedToken = try UmbraMCPDiscoveryStore.generateToken()
        await server.router.rotateToken(to: rotatedToken)

        var staleAuthRequest = URLRequest(url: endpointURL)
        staleAuthRequest.httpMethod = "POST"
        staleAuthRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        staleAuthRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        staleAuthRequest.setValue(Version.v2026_07_28, forHTTPHeaderField: "MCP-Protocol-Version")
        staleAuthRequest.setValue("Bearer \(initialToken)", forHTTPHeaderField: "Authorization")
        staleAuthRequest.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}".utf8)
        let (_, staleResp) = try await URLSession.shared.data(for: staleAuthRequest)
        XCTAssertEqual((staleResp as? HTTPURLResponse)?.statusCode, 401)

        let rotatedTransport = HTTPClientTransport(
            endpoint: endpointURL,
            opensStandaloneStream: false,
            protocolVersion: Version.v2026_07_28,
            requestModifier: { request in
                request.setValue("Bearer \(rotatedToken)", forHTTPHeaderField: "Authorization")
            }
        )
        let rotatedClient = Client(
            name: "rotated-http-test",
            version: "1.0.0",
            configuration: .init(protocolMode: .stateless(version: Version.v2026_07_28))
        )
        _ = try await rotatedClient.connect(transport: rotatedTransport)
        let rotatedTools = try await rotatedClient.listTools()
        XCTAssertTrue(rotatedTools.tools.contains(where: { $0.name == "list_workspaces" }))
        await rotatedClient.disconnect()
        await server.stop()
    }

    func testDiscoveryStoreWrites0600RefusesSymlinksAndCleansUpMatchingPID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-mcp-discovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("mcp-server.json")
        let descriptor = UmbraMCPEndpointDescriptor(
            endpoint: "http://127.0.0.1:51234/mcp",
            token: "abc123token"
        )
        try UmbraMCPDiscoveryStore.write(descriptor, to: fileURL)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let loaded = try XCTUnwrap(try UmbraMCPDiscoveryStore.read(from: fileURL))
        XCTAssertEqual(loaded, descriptor)
        XCTAssertTrue(loaded.isProcessAlive)

        // Removing with a non-matching PID must leave the file intact.
        UmbraMCPDiscoveryStore.remove(at: fileURL, matchingPID: descriptor.pid + 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Removing with the matching PID deletes it.
        UmbraMCPDiscoveryStore.remove(at: fileURL, matchingPID: descriptor.pid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // Symlink refusal.
        let target = dir.appendingPathComponent("other.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        XCTAssertThrowsError(try UmbraMCPDiscoveryStore.write(descriptor, to: fileURL))
        XCTAssertThrowsError(try UmbraMCPDiscoveryStore.read(from: fileURL))
    }
}
