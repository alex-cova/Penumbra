import Foundation
import MCP
import UmbraMCPSupport

private func logStderr(_ message: String) {
    let line = "[umbra-mcp] \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
}

private enum BridgeError: Error, LocalizedError {
    case umbraNotRunning(String)
    case invalidArguments(String)

    var errorDescription: String? {
        switch self {
        case .umbraNotRunning(let detail):
            return "\(detail) Launch Umbra and enable the IDE MCP Server in Settings ▸ Agent ▸ Agents & Integrations."
        case .invalidArguments(let detail):
            return detail
        }
    }
}

private struct BridgeOptions: Sendable {
    var endpoint: URL?
    var token: String?
    var discoveryFile: URL
    var workspace: String?

    static func parse(_ arguments: [String]) throws -> BridgeOptions? {
        var endpoint: URL?
        var token: String?
        var discoveryFile = UmbraMCPDiscoveryStore.defaultFileURL()
        var workspace: String?

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                let usage = """
                Usage: umbra-mcp [options]

                Bridges MCP over stdio to a running Umbra IDE Streamable HTTP MCP server.

                Options:
                  --endpoint <url>          Explicit Umbra MCP endpoint URL (overrides discovery file)
                  --token <token>           Explicit Bearer token (overrides discovery file)
                  --discovery-file <path>   Custom path to mcp-server.json
                  --workspace <path-or-id>  Default workspace path or window ID (sent via X-Umbra-Workspace)
                  -h, --help                Show this help message
                """
                FileHandle.standardError.write(Data((usage + "\n").utf8))
                return nil
            case "--endpoint":
                index += 1
                guard index < arguments.count, let url = URL(string: arguments[index]) else {
                    throw BridgeError.invalidArguments("Expected valid URL after --endpoint.")
                }
                endpoint = url
            case "--token":
                index += 1
                guard index < arguments.count else {
                    throw BridgeError.invalidArguments("Expected token value after --token.")
                }
                token = arguments[index]
            case "--discovery-file":
                index += 1
                guard index < arguments.count else {
                    throw BridgeError.invalidArguments("Expected path after --discovery-file.")
                }
                discoveryFile = URL(fileURLWithPath: arguments[index])
            case "--workspace":
                index += 1
                guard index < arguments.count else {
                    throw BridgeError.invalidArguments("Expected workspace path or ID after --workspace.")
                }
                workspace = arguments[index]
            default:
                throw BridgeError.invalidArguments("Unknown option: \(arg)")
            }
            index += 1
        }

        return BridgeOptions(
            endpoint: endpoint,
            token: token,
            discoveryFile: discoveryFile,
            workspace: workspace
        )
    }
}

/// Manages the upstream Streamable HTTP MCP connection to Umbra, automatically re-reading
/// `mcp-server.json` and reconnecting if Umbra restarts or rotates its Bearer token.
private actor UpstreamBridge {
    private struct Target: Equatable, Sendable {
        var endpoint: URL
        var token: String
    }

    private let options: BridgeOptions
    private weak var stdioServer: Server?
    private var client: Client?
    private var activeTarget: Target?

    init(options: BridgeOptions, stdioServer: Server) {
        self.options = options
        self.stdioServer = stdioServer
    }

    func shutdown() async {
        if let client {
            await client.disconnect()
        }
        client = nil
        activeTarget = nil
    }

    func withClient<T: Sendable>(
        _ operation: @Sendable (Client) async throws -> T
    ) async throws -> T {
        let firstClient = try await ensureConnected(forceRefresh: false)
        do {
            return try await operation(firstClient)
        } catch {
            // Re-read discovery and retry once in case Umbra restarted or rotated its token.
            guard Self.shouldReconnect(after: error) else {
                throw error
            }
            logStderr("Upstream request failed (\(error.localizedDescription)); refreshing discovery and retrying once.")
            let refreshedClient = try await ensureConnected(forceRefresh: true)
            return try await operation(refreshedClient)
        }
    }

    private func resolveTarget() throws -> Target {
        if let endpoint = options.endpoint {
            if let token = options.token {
                return Target(endpoint: endpoint, token: token)
            }
            if let descriptor = try? UmbraMCPDiscoveryStore.read(from: options.discoveryFile) {
                return Target(endpoint: endpoint, token: descriptor.token)
            }
            throw BridgeError.umbraNotRunning("No Bearer token provided for \(endpoint.absoluteString).")
        }

        let descriptor: UmbraMCPEndpointDescriptor?
        do {
            descriptor = try UmbraMCPDiscoveryStore.read(from: options.discoveryFile)
        } catch {
            throw BridgeError.umbraNotRunning("Could not read Umbra MCP discovery file (\(error.localizedDescription)).")
        }

        guard let descriptor else {
            throw BridgeError.umbraNotRunning("Umbra IDE MCP server is not running.")
        }
        guard descriptor.isProcessAlive else {
            throw BridgeError.umbraNotRunning("Umbra IDE (PID \(descriptor.pid)) is no longer running.")
        }
        guard let url = URL(string: descriptor.endpoint) else {
            throw BridgeError.umbraNotRunning("Invalid Umbra MCP endpoint URL in discovery file.")
        }
        return Target(endpoint: url, token: descriptor.token)
    }

    private func ensureConnected(forceRefresh: Bool) async throws -> Client {
        let target = try resolveTarget()
        if !forceRefresh, let client, activeTarget == target {
            return client
        }

        if let existing = client {
            await existing.disconnect()
            client = nil
            activeTarget = nil
        }

        let workspaceHeader = options.workspace
        let bearerToken = target.token
        let transport = HTTPClientTransport(
            endpoint: target.endpoint,
            opensStandaloneStream: true,
            protocolVersion: Version.latestHandshake,
            requestModifier: { request in
                request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                if let workspaceHeader, !workspaceHeader.isEmpty {
                    request.setValue(workspaceHeader, forHTTPHeaderField: UmbraMCPConstants.workspaceHeader)
                }
            }
        )

        let newClient = Client(
            name: "umbra-mcp-bridge",
            version: "1.0.0",
            configuration: .default
        )

        _ = await newClient.addNotificationHandler(for: ToolListChangedNotification.self) { [weak self] _ in
            await self?.forwardToolListChanged()
        }
        _ = await newClient.addNotificationHandler(for: ResourceListChangedNotification.self) { [weak self] _ in
            await self?.forwardResourceListChanged()
        }
        _ = await newClient.addNotificationHandler(for: PromptListChangedNotification.self) { [weak self] _ in
            await self?.forwardPromptListChanged()
        }

        do {
            _ = try await newClient.connect(transport: transport)
        } catch {
            await newClient.disconnect()
            throw BridgeError.umbraNotRunning("Could not connect to Umbra MCP server at \(target.endpoint.absoluteString): \(error.localizedDescription)")
        }

        client = newClient
        activeTarget = target
        return newClient
    }

    private func forwardToolListChanged() async {
        guard let stdioServer else { return }
        try? await stdioServer.notify(ToolListChangedNotification.message())
    }

    private func forwardResourceListChanged() async {
        guard let stdioServer else { return }
        try? await stdioServer.notify(ResourceListChangedNotification.message())
    }

    private func forwardPromptListChanged() async {
        guard let stdioServer else { return }
        try? await stdioServer.notify(PromptListChangedNotification.message())
    }

    private static func shouldReconnect(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if case let mcpError as MCPError = error {
            switch mcpError {
            case .transportError, .connectionClosed, .notConnected:
                return true
            default:
                return false
            }
        }
        return true
    }
}

@main
enum UmbraMCPMain {
    static func main() async {
        let options: BridgeOptions
        do {
            guard let parsed = try BridgeOptions.parse(CommandLine.arguments) else {
                return
            }
            options = parsed
        } catch {
            logStderr(error.localizedDescription)
            Foundation.exit(2)
        }

        let server = Server(
            info: Implementation(
                name: UmbraMCPConstants.serverName,
                version: "1.0.0",
                title: UmbraMCPConstants.serverTitle,
                description: UmbraMCPConstants.serverDescription
            ),
            instructions: """
            Umbra IDE MCP stdio bridge. Forwards requests to the running Umbra IDE Streamable HTTP MCP server.
            """,
            capabilities: [
                .tools(listChanged: true),
                .resources(listChanged: true),
                .prompts(listChanged: true),
                .completions,
            ]
        )

        let upstream = UpstreamBridge(options: options, stdioServer: server)

        await server.setHandler(for: ListTools.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.listTools(cursor: params.cursor)
                }
            } catch let error as BridgeError {
                logStderr(error.localizedDescription)
                return ListTools.Result(tools: [
                    Tool(
                        name: "umbra_status",
                        description: "Check Umbra IDE MCP server status (Umbra is currently not running or its MCP server is disabled).",
                        inputSchema: ["type": "object", "properties": [:]],
                        title: "Umbra Status",
                        annotations: [.readOnly]
                    ),
                ])
            }
        }

        await server.setHandler(for: CallTool.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.callTool(
                        name: params.name,
                        arguments: params.arguments,
                        meta: params.meta
                    )
                }
            } catch let error as BridgeError {
                return CallTool.Result(
                    content: [.text(error.localizedDescription)],
                    isError: true
                )
            } catch let error as MCPError {
                throw error
            } catch {
                return CallTool.Result(
                    content: [.text(error.localizedDescription)],
                    isError: true
                )
            }
        }

        await server.setHandler(for: ListResources.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.listResources(cursor: params.cursor)
                }
            } catch is BridgeError {
                return ListResources.Result(resources: [])
            }
        }

        await server.setHandler(for: ListResourceTemplates.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.listResourceTemplates(cursor: params.cursor)
                }
            } catch is BridgeError {
                return ListResourceTemplates.Result(templates: [])
            }
        }

        await server.setHandler(for: ReadResource.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.readResource(uri: params.uri)
                }
            } catch let error as BridgeError {
                throw MCPError.resourceNotFound(uri: params.uri, message: error.localizedDescription)
            }
        }

        await server.setHandler(for: ListPrompts.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.listPrompts(cursor: params.cursor)
                }
            } catch is BridgeError {
                return ListPrompts.Result(prompts: [])
            }
        }

        await server.setHandler(for: GetPrompt.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    try await client.getPrompt(name: params.name, arguments: params.arguments)
                }
            } catch let error as BridgeError {
                throw MCPError.invalidRequest(error.localizedDescription)
            }
        }

        await server.setHandler(for: Complete.self) { params, _ in
            do {
                return try await upstream.withClient { client in
                    switch params.reference {
                    case .prompt(let ref):
                        return try await client.complete(
                            promptName: ref.name,
                            argumentName: params.argument.name,
                            argumentValue: params.argument.value,
                            resolvedArguments: params.context?.arguments
                        )
                    case .resource(let ref):
                        return try await client.complete(
                            resourceURI: ref.uri,
                            argumentName: params.argument.name,
                            argumentValue: params.argument.value,
                            resolvedArguments: params.context?.arguments
                        )
                    case .unknown:
                        return Complete.Result(completion: .init(values: [], total: 0, hasMore: false))
                    }
                }
            } catch is BridgeError {
                return Complete.Result(completion: .init(values: [], total: 0, hasMore: false))
            }
        }

        let transport = StdioTransport()
        do {
            try await server.start(transport: transport)
            try await server.waitUntilFinished()
        } catch MCPError.connectionClosed {
            // Normal EOF shutdown from MCP host.
        } catch {
            logStderr("Bridge stopped with error: \(error.localizedDescription)")
        }

        await server.stop()
        await upstream.shutdown()
    }
}
