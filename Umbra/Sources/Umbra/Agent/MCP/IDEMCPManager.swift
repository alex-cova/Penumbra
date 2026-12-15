import AgentKit
import Foundation
import Observation

/// What Settings shows for one server.
struct IDEMCPServerState: Identifiable, Equatable {
    enum Kind: Equatable {
        /// `tokens`: what the server's listed tools add to every request (0 when all are reached by search).
        case running(tools: Int, tokens: Int, searchOnly: Bool)
        case failed(String)
        case waiting(String)
        case off
    }

    var id: String
    var name: String
    var kind: Kind
    /// What a running server lists besides tools.
    var resources = 0
    var prompts = 0
    /// Names this server from this origin when the user opens its resources to the model.
    var grantKey: String?
}

/// One tool in the Settings list.
struct IDEMCPToolRow: Identifiable, Equatable {
    var server: String
    /// The server's own name.
    var name: String
    var summary: String
    var tokens: Int
    var isHidden: Bool
    var isDeferred: Bool

    var id: String { server + "/" + name }
}

/// The window's MCP servers: which ones to use (the ones the user added and switched on, and the
/// project's that they allowed), one `MCPHub` that runs them, and what to tell the user when one does
/// not start. Servers start when a chat first needs them, never when a window opens, and stop when the
/// window closes.
@MainActor
@Observable
final class IDEMCPManager {
    private let store: IDEMCPStore
    private(set) var project = IDEMCPProjectConfig.Loaded()
    private(set) var states: [IDEMCPServerState] = []
    /// Every tool of every running server, hidden ones included, with what it costs, for Settings.
    private(set) var toolRows: [String: [IDEMCPToolRow]] = [:]
    /// What the running servers list, for `@mcp:` and `/mcp__…`. Empty until they have started.
    private(set) var resources: [MCPServerResource] = []
    private(set) var prompts: [MCPServerPrompt] = []

    @ObservationIgnored private var projectRoot: URL?
    @ObservationIgnored private var hub: MCPHub?
    @ObservationIgnored private var hubKey = ""
    @ObservationIgnored private var registry = TransportRegistry()
    @ObservationIgnored private var last: Task<Void, Never>?

    init(store: IDEMCPStore) {
        self.store = store
    }

    /// Re-reads the project's files. Cheap (two small files); called when a chat needs the servers and
    /// when Settings opens.
    func refreshProject(root: URL?) {
        projectRoot = root
        project = root.map(IDEMCPProjectConfig.load(root:)) ?? IDEMCPProjectConfig.Loaded()
        if hub == nil { states = idleStates() }
    }

    func allow(_ config: MCPServerConfig) {
        store.trust(config)
        if hub == nil { states = idleStates() }
    }

    func revoke(_ config: MCPServerConfig) {
        store.decline(config)
        if hub == nil { states = idleStates() }
    }

    struct Prepared {
        var hub: MCPHub?
        /// Lines for the transcript: servers that did not start, or listed only part of what they have.
        var notices: [String] = []
    }

    /// The hub for the servers in use now, starting it if the set changed. `confirm` asks the user about
    /// project servers they have not answered yet; `willStart` is called before a start that may take
    /// a while. `nil` hub: nothing to use.
    func prepare(
        root: URL, provider: String = "", confirm: @escaping @MainActor ([MCPServerConfig]) async -> Set<String>,
        willStart: @escaping @MainActor () -> Void
    ) async -> Prepared {
        await serialized { [self] in
            refreshProject(root: root)
            let unanswered = project.servers.filter { !store.isTrusted($0) && !store.isDeclined($0) }
            if !unanswered.isEmpty {
                let allowed = await confirm(unanswered)
                for server in unanswered {
                    if allowed.contains(IDEMCPStore.fingerprint(of: server)) { store.trust(server) } else { store.decline(server) }
                }
            }
            let added = store.enabledConfigs(), listed = project.servers.filter { store.isTrusted($0) }
            let active = added + listed
            let projectScope = IDEMCPStore.projectScope(root)
            let readable = added.filter { store.allowsModelResources(IDEMCPStore.grantKey(of: $0, scope: IDEMCPStore.userScope)) }
                + listed.filter { store.allowsModelResources(IDEMCPStore.grantKey(of: $0, scope: projectScope)) }
            let hidden = store.hiddenMap
            let deferral = store.deferral(provider: provider)
            let key = active.map(\.canonicalText).sorted().joined(separator: "\u{1}") + "|" + root.path + "|" + provider
                + "|" + hidden.keys.sorted().map { "\($0)=\(hidden[$0]!.sorted().joined(separator: ","))" }.joined(separator: ";")
                + "|" + String(describing: deferral)
                + "|" + readable.map(\.canonicalText).sorted().joined(separator: "\u{1}")
            if active.isEmpty {
                await stop()
                states = idleStates()
                return Prepared()
            }
            if let hub, key == hubKey {
                // A server may have announced new tools since the last message: pick them up now, at a
                // turn boundary, so the next session is built with the new list.
                await hub.refreshStaleLists()
                await syncRowsAndStates(from: hub, statuses: await hub.statuses, provider: provider) { [registry] name in
                    registry.recentStandardError(for: name)
                }
                return Prepared(hub: hub)
            }

            await stop()
            willStart()
            let registry = self.registry
            let loginPath = await IDELoginShellPath.shared.entries()
            let newHub = MCPHub(
                servers: active, trimming: .standard, hidden: hidden, deferral: deferral, modelResourceAccess: readable
            ) { config in
                switch config.transport {
                case .stdio(let command, let args, let env):
                    let environment = AgentCommandEnvironment.make(javaHome: nil, loginPath: loginPath, extras: env)
                    let definition = IDEACPDefinition(name: config.name, command: command, args: args)
                    guard definition.resolvedExecutable(pathValue: environment["PATH"] ?? "") != nil else {
                        throw MCPError.server(code: -32000, message: "Could not find “\(command)” on PATH. Install it, or give its full path.")
                    }
                    let transport = IDEACPTransport(definition: definition, workingDirectory: root, environment: environment)
                    registry.set(transport, for: config.name)
                    return transport
                case .http(let url, let headers):
                    // OAuth (a token provider) is not built yet; servers that take a Bearer [REDACTED] work today.
                    guard let endpoint = URL(string: url), let scheme = endpoint.scheme?.lowercased(),
                          scheme == "http" || scheme == "https"
                    else {
                        throw MCPError.server(code: -32000, message: "“\(config.name)” is not a valid http or https URL.")
                    }
                    return MCPHTTPTransport(url: endpoint, headers: headers)
                }
            }
            let statuses = await newHub.start()
            hub = newHub
            hubKey = key
            await syncRowsAndStates(from: newHub, statuses: statuses, provider: provider) { [registry] name in
                registry.recentStandardError(for: name)
            }
            var notices: [String] = []
            for status in statuses {
                if case .failed(let reason) = status.state {
                    let detail = Self.withStandardError(reason, registry.recentStandardError(for: status.name))
                    notices.append("MCP server “\(status.name)” did not start: \(detail)")
                }
                if let note = status.note { notices.append("MCP server “\(status.name)”: \(note)") }
            }
            return Prepared(hub: newHub, notices: notices)
        }
    }

    /// Stops every server. Called when the window closes.
    func shutdown() {
        Task { await self.serialized { [self] in await stop() } }
    }

    // MARK: - What the user picked

    /// Reads a resource the user named with `@mcp:`. The server is the identifier the lists give.
    func readResource(server: String, uri: String) async throws -> MCPResourceContents {
        try await running(server).readResource(server: server, uri: uri)
    }

    func prompt(commandName: String) -> MCPServerPrompt? {
        prompts.first { $0.commandName.caseInsensitiveCompare(commandName) == .orderedSame }
    }

    func messages(for prompt: MCPServerPrompt, arguments: [String: String]) async throws -> MCPPromptMessages {
        try await running(prompt.server).getPrompt(server: prompt.server, name: prompt.prompt.name, arguments: arguments)
    }

    private func running(_ server: String) async throws -> MCPHub {
        guard let hub, await hub.hasServer(server) else {
            throw MCPError.server(code: -32000, message: "There is no running MCP server named “\(server)”.")
        }
        return hub
    }

    // MARK: - Internals

    private func stop() async {
        let old = hub
        hub = nil
        hubKey = ""
        resources = []
        prompts = []
        let oldRegistry = registry
        registry = TransportRegistry()
        await old?.close()
        oldRegistry.terminateAll()
    }

    /// What Settings shows, from one hub: each server's tools and costs, and whether it runs.
    private func syncRowsAndStates(
        from hub: MCPHub, statuses: [MCPServerStatus], provider: String, standardError: (String) -> String
    ) async {
        var running: [String: IDEMCPServerState.Kind] = [:]
        let summaries = await hub.summaries
        var rows: [String: [IDEMCPToolRow]] = [:]
        for summary in summaries {
            let tokens = ToolCost.tokens(of: summary.definition, provider: provider)
            let first = summary.description.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            rows[summary.server, default: []].append(IDEMCPToolRow(
                server: summary.server, name: summary.remoteName, summary: String(first.prefix(160)), tokens: tokens,
                isHidden: summary.isHidden, isDeferred: summary.isDeferred))
        }
        for (server, list) in rows {
            store.remember(list.map { IDEMCPKnownTool(name: $0.name, tokens: $0.tokens, summary: $0.summary) }, server: server)
        }
        toolRows = rows
        resources = await hub.resources
        prompts = await hub.prompts
        for status in statuses {
            switch status.state {
            case .connected(let tools):
                let mine = rows[status.name] ?? []
                let listed = mine.filter { !$0.isHidden && !$0.isDeferred }
                running[status.name] = .running(
                    tools: tools, tokens: listed.reduce(0) { $0 + $1.tokens }, searchOnly: !mine.isEmpty && mine.allSatisfy { $0.isDeferred || $0.isHidden } && mine.contains { $0.isDeferred })
            case .failed(let reason):
                let detail = Self.withStandardError(reason, standardError(status.name))
                running[status.name] = .failed(detail)
            }
        }
        states = idleStates(running: running)
    }

    /// Runs `body` after everything queued before it, so two chats asking at once start the servers once.
    private func serialized<T: Sendable>(_ body: @escaping @MainActor () async -> T) async -> T {
        let previous = last
        let task = Task { @MainActor () -> T in
            await previous?.value
            return await body()
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    private func idleStates(running: [String: IDEMCPServerState.Kind] = [:]) -> [IDEMCPServerState] {
        let resourceCounts = Dictionary(resources.map { ($0.serverName, 1) }, uniquingKeysWith: +)
        let promptCounts = Dictionary(prompts.map { ($0.serverName, 1) }, uniquingKeysWith: +)
        var result: [IDEMCPServerState] = []
        for entry in store.servers {
            let waiting = entry.isRemote ? "Contacted with the next message" : "Starts with the next message"
            let kind: IDEMCPServerState.Kind = store.isEnabled(entry.id) ? (running[entry.displayName] ?? .waiting(waiting)) : .off
            var state = IDEMCPServerState(id: "user:\(entry.id)", name: entry.displayName, kind: kind)
            if store.isEnabled(entry.id) {
                state.resources = resourceCounts[entry.displayName] ?? 0
                state.prompts = promptCounts[entry.displayName] ?? 0
                state.grantKey = IDEMCPStore.grantKey(of: store.config(for: entry), scope: IDEMCPStore.userScope)
            }
            result.append(state)
        }
        for server in project.servers {
            let kind: IDEMCPServerState.Kind = store.isTrusted(server)
                ? (running[server.name] ?? .waiting("Starts with the next message"))
                : (store.isDeclined(server) ? .off : .waiting("Waiting for your OK"))
            var state = IDEMCPServerState(id: "project:\(server.name)", name: server.name, kind: kind)
            if store.isTrusted(server), let projectRoot {
                state.resources = resourceCounts[server.name] ?? 0
                state.prompts = promptCounts[server.name] ?? 0
                state.grantKey = IDEMCPStore.grantKey(of: server, scope: IDEMCPStore.projectScope(projectRoot))
            }
            result.append(state)
        }
        return result
    }

    static func withStandardError(_ reason: String, _ standardError: String) -> String {
        let tail = standardError.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return tail.isEmpty ? reason : "\(reason) (\(String(tail.suffix(300))))"
    }
}

/// The transports a hub made, so a start that failed can be explained with what the process said.
final class TransportRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [String: IDEACPTransport] = [:]

    func set(_ transport: IDEACPTransport, for name: String) { lock.withLock { transports[name] = transport } }

    func recentStandardError(for name: String) -> String { lock.withLock { transports[name]?.recentStderr ?? "" } }

    func terminateAll() {
        let all = lock.withLock { () -> [IDEACPTransport] in
            defer { transports = [:] }
            return Array(transports.values)
        }
        for transport in all { transport.terminate() }
    }
}
