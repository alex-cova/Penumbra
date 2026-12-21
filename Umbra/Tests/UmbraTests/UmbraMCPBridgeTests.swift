import Foundation
import MCP
@testable import Umbra
import UmbraMCPSupport
import XCTest

final class UmbraMCPBridgeTests: XCTestCase {
    /// Locates the built `umbra-mcp` executable next to the test bundle or inside SwiftPM's build products.
    private func locateBridgeBinary() throws -> URL {
        let testBundleURL = Bundle(for: UmbraMCPBridgeTests.self).bundleURL
        let candidates = [
            testBundleURL.deletingLastPathComponent().appendingPathComponent("umbra-mcp"),
            testBundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("umbra-mcp"),
        ]
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("umbra-mcp executable not found next to test bundle (\(candidates.map(\.path).joined(separator: ", ")))")
    }

    private func sendLine(_ object: [String: Any], to handle: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try handle.write(contentsOf: data)
    }

    /// Reads one newline-delimited JSON-RPC message from stdout with a timeout.
    private func readJSONLine(from stdout: FileHandle, buffer: inout Data, timeout: TimeInterval = 5.0) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: 0..<newline)
                buffer.removeSubrange(0...newline)
                if lineData.isEmpty { continue }
                let obj = try JSONSerialization.jsonObject(with: lineData) as? [String: Any]
                return try XCTUnwrap(obj)
            }
            let fd = stdout.fileDescriptor
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 50)
            if ready > 0 {
                var chunk = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    buffer.append(contentsOf: chunk[0..<count])
                } else {
                    break
                }
            }
        }
        XCTFail("Timed out waiting for JSON-RPC line from umbra-mcp")
        throw NSError(domain: "UmbraMCPBridgeTests", code: 1)
    }

    func testStdioBridgeEndToEndAgainstLiveHTTPServer() async throws {
        let binaryURL = try locateBridgeBinary()
        let token = try UmbraMCPDiscoveryStore.generateToken()
        let provider = await MainActor.run { FakeMCPWorkspaceProvider() }
        let server = try await IDEMCPHTTPServer.start(
            requestedPort: 0,
            token: token,
            permissions: IDEMCPServerPermissions(allowEdits: false, allowBuilds: false),
            provider: provider
        )
        defer { Task { await server.stop() } }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-mcp-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let discoveryURL = tempDir.appendingPathComponent("mcp-server.json")
        try UmbraMCPDiscoveryStore.write(
            UmbraMCPEndpointDescriptor(endpoint: server.endpointURLString, token: token),
            to: discoveryURL
        )

        let process = Process()
        process.executableURL = binaryURL
        process.arguments = [
            "--discovery-file", discoveryURL.path,
            "--workspace", "ws-main",
        ]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
        }

        var buffer = Data()

        // 1. initialize
        try sendLine([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "bridge-test", "version": "1.0"],
            ],
        ], to: stdinPipe.fileHandleForWriting)

        let initResp = try readJSONLine(from: stdoutPipe.fileHandleForReading, buffer: &buffer)
        XCTAssertEqual(initResp["id"] as? Int, 1)
        let initResult = try XCTUnwrap(initResp["result"] as? [String: Any])
        let serverInfo = try XCTUnwrap(initResult["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, UmbraMCPConstants.serverName)

        // 2. notifications/initialized
        try sendLine([
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ], to: stdinPipe.fileHandleForWriting)

        // 3. tools/list
        try sendLine([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
        ], to: stdinPipe.fileHandleForWriting)

        let toolsResp = try readJSONLine(from: stdoutPipe.fileHandleForReading, buffer: &buffer)
        XCTAssertEqual(toolsResp["id"] as? Int, 2)
        let toolsResult = try XCTUnwrap(toolsResp["result"] as? [String: Any])
        let tools = try XCTUnwrap(toolsResult["tools"] as? [[String: Any]])
        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(toolNames.contains("list_workspaces"))
        XCTAssertTrue(toolNames.contains("get_editor_state"))

        // 4. tools/call list_workspaces
        try sendLine([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": [
                "name": "list_workspaces",
                "arguments": [:],
            ],
        ], to: stdinPipe.fileHandleForWriting)

        let callResp = try readJSONLine(from: stdoutPipe.fileHandleForReading, buffer: &buffer)
        XCTAssertEqual(callResp["id"] as? Int, 3)
        let callResult = try XCTUnwrap(callResp["result"] as? [String: Any])
        XCTAssertEqual(callResult["isError"] as? Bool ?? false, false)
        let structured = try XCTUnwrap(callResult["structuredContent"] as? [String: Any])
        let workspaces = try XCTUnwrap(structured["workspaces"] as? [[String: Any]])
        XCTAssertEqual(workspaces.first?["id"] as? String, "ws-main")

        // 5. Clean EOF shutdown
        try stdinPipe.fileHandleForWriting.close()
        let exitDeadline = Date().addingTimeInterval(5.0)
        while process.isRunning && Date() < exitDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(process.isRunning, "umbra-mcp should exit cleanly on stdin EOF")
        XCTAssertEqual(process.terminationStatus, 0)
        await server.stop()
    }

    func testStdioBridgeGracefulOfflineResponseWhenUmbraNotRunning() async throws {
        let binaryURL = try locateBridgeBinary()
        let missingDiscovery = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-mcp-missing-\(UUID().uuidString).json")

        let process = Process()
        process.executableURL = binaryURL
        process.arguments = ["--discovery-file", missingDiscovery.path]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
        }

        var buffer = Data()

        // initialize still succeeds when Umbra is not running.
        try sendLine([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "offline-test", "version": "1.0"],
            ],
        ], to: stdinPipe.fileHandleForWriting)

        let initResp = try readJSONLine(from: stdoutPipe.fileHandleForReading, buffer: &buffer)
        XCTAssertEqual(initResp["id"] as? Int, 1)
        XCTAssertNotNil(initResp["result"])

        try sendLine(["jsonrpc": "2.0", "method": "notifications/initialized"], to: stdinPipe.fileHandleForWriting)

        // Tool call returns an actionable isError: true result pointing the user to Umbra Settings.
        try sendLine([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "list_workspaces", "arguments": [:]],
        ], to: stdinPipe.fileHandleForWriting)

        let callResp = try readJSONLine(from: stdoutPipe.fileHandleForReading, buffer: &buffer)
        let callResult = try XCTUnwrap(callResp["result"] as? [String: Any])
        XCTAssertEqual(callResult["isError"] as? Bool, true)
        let content = try XCTUnwrap(callResult["content"] as? [[String: Any]])
        let message = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(message.contains("Settings"))

        try stdinPipe.fileHandleForWriting.close()
        let exitDeadline = Date().addingTimeInterval(5.0)
        while process.isRunning && Date() < exitDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
