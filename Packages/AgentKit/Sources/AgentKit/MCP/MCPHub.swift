// swiftlint:disable file_length
import Foundation

public struct MCPServerStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case connected(tools: Int)
        case failed(String)
        /// The server answered 401: the user has to sign in before it offers anything.
        case needsAuthorization
    }

    public var name: String
    public var state: State
    /// Something that did not work on a server that did connect (its resource or prompt list).
    public var note: String?

    public init(name: String, state: State, note: String? = nil) {
        self.name = name
        self.state = state
        self.note = note
    }
}

/// A resource of one server, with the identifier that addresses it and the name the user gave.
public struct MCPServerResource: Sendable, Equatable {
    public var server: String
    public var serverName: String
    public var resource: MCPResourceInfo
}

public struct MCPServerPrompt: Sendable, Equatable {
    public var server: String
    public var serverName: String
    public var prompt: MCPPromptInfo

    /// What a host calls the prompt as a slash command.
    public var commandName: String { MCPNaming.toolName(server: server, tool: prompt.name) }
}

/// When a server's tools are reached through `tool_search` and `tool_call` instead of being listed in
/// every request (`MCPGateway.swift`). The listing costs tokens on every request whether or not a tool is
/// used, and a server with dozens of tools costs more than the conversation does.
public struct MCPDeferral: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case never
        /// By size: over `budgetTokens` or `toolCount`.
        case automatic
        case always
    }

    public var mode: Mode
    public var budgetTokens: Int
    public var toolCount: Int
    /// For `ToolCost`: the provider the tokens are counted for.
    public var provider: String
    /// A server named here (by the name the user gave it) overrides `mode`.
    public var perServer: [String: Mode]

    public init(mode: Mode = .never, budgetTokens: Int = 3_000, toolCount: Int = 20, provider: String = "", perServer: [String: Mode] = [:]) {
        self.mode = mode
        self.budgetTokens = budgetTokens
        self.toolCount = toolCount
        self.provider = provider
        self.perServer = perServer
    }

    public static let never = Self()

    func mode(for server: String) -> Mode { perServer[server] ?? mode }
}

/// One tool of one server as the hub knows it, for Settings: what the server wrote, what is sent, and
/// whether it is hidden or reached through the gateway.
public struct MCPToolSummary: Sendable, Equatable, Identifiable {
    public var id: String { name }
    /// The server's name as the user wrote it.
    public var server: String
    /// The name the model sees (`mcp__server__tool`).
    public var name: String
    public var remoteName: String
    /// The server's own description, untrimmed.
    public var description: String
    /// What a request carries for the tool when it is listed.
    public var definition: ToolDefinition
    public var isHidden: Bool
    public var isDeferred: Bool
}

/// The MCP servers one window uses: connects them, offers their tools as ordinary `AgentTool`s, and
/// routes calls. The host supplies how a server is started (`makeTransport`: it spawns the process and
/// decides whether the user has agreed) so AgentKit starts nothing itself.
///
/// The tool list is read once, when `start()` ends, and does not change afterwards: it is part of the
/// request prefix, and a list that moved between turns would break the provider's cache. A server that
/// stops mid-session is started again by the next call that needs it, a few times at most.
public actor MCPHub {
// swiftlint:disable:previous type_body_length
    public typealias TransportFactory = @Sendable (MCPServerConfig) throws -> any ACPTransport

    private struct ToolSpec: Equatable {
        var name: String
        /// The server's identifier, as used in tool names.
        var server: String
        var serverName: String
        var original: MCPToolInfo
        var info: MCPToolInfo
        var isHidden: Bool
        var isDeferred: Bool
    }

    private struct Entry {
        var config: MCPServerConfig
        var client: MCPClient?
        /// The lists the server said changed since they were read.
        var stale: Set<MCPListKind> = []
        var resources: [MCPResourceInfo] = []
        var prompts: [MCPPromptInfo] = []
    }

    public static let maxRestarts = 3

    private let makeTransport: TransportFactory
    private let connectTimeout: TimeInterval
    private let callTimeout: TimeInterval
    private let trimming: ToolTrimming
    private let hidden: [String: Set<String>]
    private let deferral: MCPDeferral
    private let modelResourceAccess: [MCPServerConfig]
    /// The servers whose resources the model may read, fixed at start like the tool list.
    private var resourceServers: [(identifier: String, name: String)] = []
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var specs: [ToolSpec] = []
    private var restarts: [String: Int] = [:]
    private var reconnecting: [String: Task<MCPClient, Error>] = [:]
    private var closed = false
    public private(set) var statuses: [MCPServerStatus] = []

    public init(
        servers: [MCPServerConfig], connectTimeout: TimeInterval = 30, callTimeout: TimeInterval = 120,
        trimming: ToolTrimming = .none, hidden: [String: Set<String>] = [:], deferral: MCPDeferral = .never,
        modelResourceAccess: [MCPServerConfig] = [],
        makeTransport: @escaping TransportFactory
    ) {
        self.makeTransport = makeTransport
        self.connectTimeout = connectTimeout
        self.callTimeout = callTimeout
        self.trimming = trimming
        self.hidden = hidden
        self.deferral = deferral
        self.modelResourceAccess = modelResourceAccess
        // Two servers whose names clean up to the same identifier get distinct ones.
        var used = Set<String>()
        for server in servers {
            var identifier = server.identifier
            var suffix = 2
            while !used.insert(identifier).inserted {
                identifier = String(server.identifier.prefix(20)) + "_\(suffix)"
                suffix += 1
            }
            entries[identifier] = Entry(config: server, client: nil)
            order.append(identifier)
        }
    }

    // MARK: - Tools

    /// The tools to put in the session's tool list, in a fixed order (server, then tool name): the
    /// servers' listed tools, then `tool_search` and `tool_call` if any server is deferred, then the two
    /// resource tools if any server's resources are open to the model. Hidden tools are in neither.
    public var tools: [any AgentTool] {
        var result: [any AgentTool] = specs.filter { !$0.isHidden && !$0.isDeferred }
            .map { MCPTool(name: $0.name, server: $0.server, info: $0.info, hub: self) }
        let deferred = specs.filter { $0.isDeferred && !$0.isHidden }
        if !deferred.isEmpty {
            let catalog = MCPGatewayCatalog(entries: deferred.map { spec in
                MCPGatewayEntry(
                    serverName: spec.serverName,
                    tool: MCPTool(name: spec.name, server: spec.server, info: spec.info, hub: self))
            })
            result += [MCPToolSearchTool(catalog: catalog), MCPToolCallTool(catalog: catalog)]
        }
        if !resourceServers.isEmpty {
            result += [
                MCPListResourcesTool(servers: resourceServers, hub: self),
                MCPReadResourceTool(servers: resourceServers.map(\.identifier), hub: self)
            ]
        }
        return result
    }

    /// Every tool the servers offer, hidden ones included, for Settings.
    public var summaries: [MCPToolSummary] {
        specs.map { spec in
            MCPToolSummary(
                server: spec.serverName,
                name: spec.name,
                remoteName: spec.original.name,
                description: spec.original.description,
                definition: MCPTool(name: spec.name, server: spec.server, info: spec.info, hub: self).definition,
                isHidden: spec.isHidden,
                isDeferred: spec.isDeferred)
        }
    }

    /// Changes when a tool's name, description or schema does, or when a tool is hidden or deferred. A
    /// host puts it in its session fingerprint, so a changed server starts a new session instead of
    /// changing a live request.
    public var fingerprint: String {
        let parts = specs.map { spec in
            "\(spec.name)\u{0}\(spec.info.description)\u{0}\((try? spec.info.inputSchema.serialized()) ?? "")"
                + "\u{0}\(spec.isHidden)\u{0}\(spec.isDeferred)"
        }
        let readable = resourceServers.map { "resources\u{0}\($0.identifier)" }
        return String(ReadLedger.hash((parts + readable).joined(separator: "\u{1}")), radix: 16)
    }

    // MARK: - Connecting

    private struct Outcome: Sendable {
        var needsAuthorization = false
        var tools: [MCPToolInfo] = []
        var failure: String?
        var resources: [MCPResourceInfo] = []
        var prompts: [MCPPromptInfo] = []
        var offersResources = false
        var note: String?
    }

    private struct ConnectedServer: Sendable {
        var identifier: String
        var client: MCPClient?
        var outcome: Outcome
    }

    private struct ListedCatalog: Sendable {
        var resources: [MCPResourceInfo]
        var prompts: [MCPPromptInfo]
        var note: String?
    }

    /// Starts every server at once and waits for all of them (each at most `connectTimeout`). One that
    /// fails is reported and the others carry on.
    @discardableResult
    public func start() async -> [MCPServerStatus] {
        guard !closed, statuses.isEmpty else {
            return statuses
        }
        let timeout = connectTimeout
        let factory = makeTransport
        var results: [String: (client: MCPClient?, outcome: Outcome)] = [:]
        await withTaskGroup(of: ConnectedServer.self) { group in
            for identifier in order {
                guard let config = entries[identifier]?.config else { continue }
                group.addTask {
                    await self.connectServer(identifier, config: config, timeout: timeout, factory: factory)
                }
            }
            for await connected in group { results[connected.identifier] = (connected.client, connected.outcome) }
        }
        var newSpecs: [ToolSpec] = []
        var usedNames = Set<String>()
        for identifier in order {
            guard let config = entries[identifier]?.config, let result = results[identifier] else { continue }
            if let failure = result.outcome.failure {
                let state: MCPServerStatus.State = result.outcome.needsAuthorization ? .needsAuthorization : .failed(failure)
                statuses.append(MCPServerStatus(name: config.name, state: state))
                continue
            }
            entries[identifier]?.client = result.client
            entries[identifier]?.resources = result.outcome.resources
            entries[identifier]?.prompts = result.outcome.prompts
            if result.outcome.offersResources, modelResourceAccess.contains(config) {
                resourceServers.append((identifier, config.name))
            }
            if let client = result.client { await adopt(client, identifier: identifier) }
            let (fresh, count) = buildSpecs(for: identifier, config: config, infos: result.outcome.tools, usedNames: &usedNames)
            newSpecs += fresh
            statuses.append(MCPServerStatus(name: config.name, state: .connected(tools: count), note: result.outcome.note))
        }
        specs = newSpecs
        // The window may have closed while the servers were starting.
        if closed { await closeClients() }
        return statuses
    }

    /// One server's handshake, off the actor so the servers in `start` still come up together.
    nonisolated private func connectServer(
        _ identifier: String, config: MCPServerConfig, timeout: TimeInterval, factory: TransportFactory
    ) async -> ConnectedServer {
        let client: MCPClient
        do {
            client = MCPClient(transport: try factory(config))
        } catch {
            return ConnectedServer(identifier: identifier, client: nil, outcome: Outcome(failure: error.localizedDescription))
        }
        let outcome = await Deadline.run(timeout) { () -> Outcome in
            do {
                try await client.start(timeout: .seconds(timeout))
                return Outcome(tools: try await client.listTools(timeout: .seconds(timeout)))
            } catch {
                var outcome = Outcome(failure: error.localizedDescription)
                outcome.needsAuthorization = (error as? MCPError) == .authorizationRequired
                return outcome
            }
        }
        guard let outcome, outcome.failure == nil else {
            await client.close()
            let failure = outcome ?? Outcome(failure: "It did not start within \(Int(timeout)) seconds.")
            return ConnectedServer(identifier: identifier, client: nil, outcome: failure)
        }
        var full = outcome
        full.offersResources = await client.offersResources
        let lists = await loadLists(client, timeout: timeout)
        full.resources = lists.resources
        full.prompts = lists.prompts
        full.note = lists.note
        return ConnectedServer(identifier: identifier, client: client, outcome: full)
    }

    /// A list that fails leaves the server and its tools usable.
    nonisolated private func loadLists(_ client: MCPClient, timeout: TimeInterval) async -> ListedCatalog {
        let resources = await Deadline.run(timeout) { () -> Result<[MCPResourceInfo], Error> in
            do { return .success(try await client.listResources(timeout: .seconds(timeout))) } catch { return .failure(error) }
        }
        let prompts = await Deadline.run(timeout) { () -> Result<[MCPPromptInfo], Error> in
            do { return .success(try await client.listPrompts(timeout: .seconds(timeout))) } catch { return .failure(error) }
        }
        var notes: [String] = []
        let resourceList: [MCPResourceInfo]
        switch resources {
        case .success(let list):
            resourceList = list
        case .failure(let error):
            resourceList = []
            notes.append("Its resources could not be listed: \(error.localizedDescription)")
        case nil:
            resourceList = []
            notes.append("Its resources could not be listed in time.")
        }
        let promptList: [MCPPromptInfo]
        switch prompts {
        case .success(let list):
            promptList = list
        case .failure(let error):
            promptList = []
            notes.append("Its prompts could not be listed: \(error.localizedDescription)")
        case nil:
            promptList = []
            notes.append("Its prompts could not be listed in time.")
        }
        return ListedCatalog(
            resources: resourceList, prompts: promptList, note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    /// Reads again the lists a server announced as changed. The host calls this at turn boundaries,
    /// never mid-turn, so the request prefix stays stable while the model is writing. Returns true when
    /// a list changed.
    @discardableResult
    public func refreshStaleLists() async -> Bool {
        let stale = order.filter { entries[$0]?.stale.isEmpty == false && entries[$0]?.client != nil }
        guard !stale.isEmpty else {
            return false
        }
        var changed = false
        for identifier in stale {
            let kinds = entries[identifier]?.stale ?? []
            entries[identifier]?.stale = []
            guard let entry = entries[identifier] else { continue }
            do {
                let client = try await liveClient(for: identifier)
                if kinds.contains(.tools) {
                    let before = specs
                    try await refreshTools(of: identifier, config: entry.config, client: client)
                    changed = changed || specs != before
                }
                if kinds.contains(.resources) {
                    let fresh = try await client.listResources(timeout: .seconds(connectTimeout))
                    changed = changed || fresh != entry.resources
                    entries[identifier]?.resources = fresh
                }
                if kinds.contains(.prompts) {
                    let fresh = try await client.listPrompts(timeout: .seconds(connectTimeout))
                    changed = changed || fresh != entry.prompts
                    entries[identifier]?.prompts = fresh
                }
            } catch {
                // A failed refresh keeps the old lists; the next call retries through liveClient.
            }
        }
        return changed
    }

    private func refreshTools(of identifier: String, config: MCPServerConfig, client: MCPClient) async throws {
        let infos = try await client.listTools(timeout: .seconds(connectTimeout))
        var usedNames = Set(specs.filter { $0.server != identifier }.map(\.name))
        let (fresh, count) = buildSpecs(for: identifier, config: config, infos: infos, usedNames: &usedNames)
        if let first = specs.firstIndex(where: { $0.server == identifier }) {
            let last = specs.lastIndex { $0.server == identifier }!
            specs.replaceSubrange(first...last, with: fresh)
        } else {
            specs += fresh
        }
        if let statusIndex = statuses.firstIndex(where: { $0.name == config.name }) {
            statuses[statusIndex].state = .connected(tools: count)
        }
    }

    // MARK: - Resources and prompts

    /// Whether `identifier` names a server that connected.
    public func hasServer(_ identifier: String) -> Bool { entries[identifier]?.client != nil }

    /// What the connected servers list, in server order.
    public var resources: [MCPServerResource] {
        order.flatMap { identifier -> [MCPServerResource] in
            guard let entry = entries[identifier] else {
                return []
            }
            return entry.resources.map { MCPServerResource(server: identifier, serverName: entry.config.name, resource: $0) }
        }
    }

    public var prompts: [MCPServerPrompt] {
        order.flatMap { identifier -> [MCPServerPrompt] in
            guard let entry = entries[identifier] else {
                return []
            }
            return entry.prompts.map { prompt in
                MCPServerPrompt(server: identifier, serverName: entry.config.name, prompt: prompt)
            }
        }
    }

    /// Reads a resource the user picked, or one the model may see (`MCPReadResourceTool` checks that).
    public func readResource(server: String, uri: String) async throws -> MCPResourceContents {
        try await withClient(server) { [callTimeout] in try await $0.readResource(uri: uri, timeout: .seconds(callTimeout)) }
    }

    public func getPrompt(server: String, name: String, arguments: [String: String]) async throws -> MCPPromptMessages {
        try await withClient(server) { [callTimeout] client in
            try await client.getPrompt(name: name, arguments: arguments, timeout: .seconds(callTimeout))
        }
    }

    /// Builds one server's tool specs with the hub's trimming, hiding and deferral, claiming names
    /// against `usedNames` like the initial start does.
    private func buildSpecs(
        for identifier: String, config: MCPServerConfig, infos: [MCPToolInfo], usedNames: inout Set<String>
    ) -> (specs: [ToolSpec], connectedCount: Int) {
        let hiddenNames = hidden[config.name] ?? []
        let sorted = infos.sorted { $0.name < $1.name }
        let listed = sorted.filter { !hiddenNames.contains($0.name) }.map { ToolDefinitionTrimmer.trim($0, trimming) }
        let deferServer: Bool
        switch deferral.mode(for: config.name) {
        case .never:
            deferServer = false
        case .always:
            deferServer = !listed.isEmpty
        case .automatic:
            let cost = ToolCost.tokens(of: listed.map { MCPTool(name: "x", server: identifier, info: $0, hub: self).definition }, provider: deferral.provider)
            deferServer = cost > deferral.budgetTokens || listed.count > deferral.toolCount
        }
        var fresh: [ToolSpec] = []
        var count = 0
        for original in sorted {
            let isHidden = hiddenNames.contains(original.name)
            var name = MCPNaming.toolName(server: identifier, tool: original.name)
            var suffix = 2
            while !usedNames.insert(name).inserted {
                name = MCPNaming.toolName(server: identifier, tool: original.name + "_\(suffix)")
                suffix += 1
            }
            fresh.append(ToolSpec(
                name: name, server: identifier, serverName: config.name, original: original,
                info: ToolDefinitionTrimmer.trim(original, trimming), isHidden: isHidden, isDeferred: deferServer))
            if !isHidden { count += 1 }
        }
        return (fresh, count)
    }

    private func markStale(_ identifier: String, _ kind: MCPListKind) {
        entries[identifier]?.stale.insert(kind)
    }

    private func adopt(_ client: MCPClient, identifier: String) async {
        await client.setListChangedHandler { [weak self, identifier] kind in await self?.markStale(identifier, kind) }
    }

    // MARK: - Calling

    func call(server: String, tool: String, arguments: JSONValue) async throws -> MCPToolResult {
        try await withClient(server) { [callTimeout] client in
            try await client.callTool(name: tool, arguments: arguments, timeout: .seconds(callTimeout))
        }
    }

    /// Runs one request on a server, starting it again when it has stopped.
    private func withClient<T: Sendable>(_ server: String, _ body: @Sendable (MCPClient) async throws -> T) async throws -> T {
        guard !closed, entries[server] != nil else { throw MCPError.closed }
        let client = try await liveClient(for: server)
        do {
            return try await body(client)
        } catch MCPError.closed {
            // It stopped between the check and the call (or while answering): start it once more.
            entries[server]?.client = nil
            let again = try await liveClient(for: server)
            return try await body(again)
        }
    }

    private func liveClient(for server: String) async throws -> MCPClient {
        if let client = entries[server]?.client, await !client.isClosed {
            return client
        }
        if let pending = reconnecting[server] {
            return try await pending.value
        }
        guard let config = entries[server]?.config else { throw MCPError.closed }
        let count = restarts[server, default: 0]
        guard count < Self.maxRestarts else {
            throw MCPError.server(code: -32_000, message: "The server “\(config.name)” keeps stopping, so it is not started again in this window. Check it in Settings.")
        }
        restarts[server] = count + 1
        let factory = makeTransport
        let timeout = connectTimeout
        let task = Task<MCPClient, Error> {
            let client = MCPClient(transport: try factory(config))
            try await client.start(timeout: .seconds(timeout))
            return client
        }
        reconnecting[server] = task
        defer { reconnecting[server] = nil }
        let client: MCPClient
        do {
            client = try await task.value
        } catch MCPError.authorizationRequired {
            // Signing in fixes this, so it does not use up a restart.
            restarts[server] = count
            throw MCPError.authorizationRequired
        }
        if closed {
            await client.close()
            throw MCPError.closed
        }
        entries[server]?.client = client
        await adopt(client, identifier: server)
        return client
    }

    // MARK: - Closing

    /// Stops every server. Nothing is started again afterwards.
    public func close() async {
        closed = true
        await closeClients()
    }

    private func closeClients() async {
        for identifier in order {
            let client = entries[identifier]?.client
            entries[identifier]?.client = nil
            await client?.close()
        }
        for task in reconnecting.values { task.cancel() }
    }
}
