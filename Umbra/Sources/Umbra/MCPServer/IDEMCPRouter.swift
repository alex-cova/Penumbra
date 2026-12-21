import Foundation
import MCP
import UmbraMCPSupport

/// Constant-time Bearer token validator for Umbra's loopback MCP server.
struct IDEMCPBearerTokenValidator: HTTPRequestValidator {
    let tokenProvider: @Sendable () async -> String

    func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        let expected = await tokenProvider()
        guard !expected.isEmpty else {
            return Self.unauthorized("MCP server token is not initialized.")
        }
        guard let rawHeader = request.value(forHeader: "Authorization") else {
            return Self.unauthorized("Missing Authorization: Bearer header.")
        }
        let parts = rawHeader.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else {
            return Self.unauthorized("Expected Authorization: Bearer <token>.")
        }
        let presented = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard UmbraMCPDiscoveryStore.tokensEqual(presented, expected) else {
            return Self.unauthorized("Invalid Bearer token.")
        }
        return nil
    }

    private static func unauthorized(_ message: String) -> HTTPResponse {
        let escaped = message.replacingOccurrences(of: "\"", with: "\\\"")
        return HTTPResponse(
            statusCode: 401,
            headers: [
                "Content-Type": "application/json",
                "WWW-Authenticate": "Bearer realm=\"umbra-mcp\"",
            ],
            body: .data(Data("{\"error\":\"\(escaped)\"}".utf8))
        )
    }
}

/// Manages one `MCP.Server` instance and its dynamic opt-in tool registrations so permission
/// toggles in Settings immediately emit `notifications/tools/list_changed`.
actor IDEMCPServerInstance {
    let server: Server
    private let provider: any IDEMCPWorkspaceProvider
    private var writeRegistrations: [Server.ToolRegistration] = []
    private var buildRegistrations: [Server.ToolRegistration] = []
    private var currentPermissions: IDEMCPServerPermissions

    init(
        server: Server,
        provider: any IDEMCPWorkspaceProvider,
        permissions: IDEMCPServerPermissions
    ) {
        self.server = server
        self.provider = provider
        self.currentPermissions = permissions
    }

    func registerInitialCapabilities(taskManager: TaskManager) async throws {
        await server.serveTasks(with: taskManager)
        await IDEMCPTools.registerReadOnlyTools(on: server, provider: provider)
        try await IDEMCPResources.register(on: server, provider: provider)
        await IDEMCPPrompts.register(on: server, provider: provider)
        if currentPermissions.allowEdits {
            writeRegistrations = await IDEMCPWriteTools.register(on: server, provider: provider)
        }
        if currentPermissions.allowBuilds {
            buildRegistrations = await IDEMCPBuildTools.register(on: server, provider: provider)
        }
    }

    func apply(permissions: IDEMCPServerPermissions) async {
        let previous = currentPermissions
        currentPermissions = permissions

        if permissions.allowEdits != previous.allowEdits {
            if permissions.allowEdits {
                writeRegistrations = await IDEMCPWriteTools.register(on: server, provider: provider)
            } else {
                for registration in writeRegistrations {
                    await registration.remove()
                }
                writeRegistrations = []
            }
        }

        if permissions.allowBuilds != previous.allowBuilds {
            if permissions.allowBuilds {
                buildRegistrations = await IDEMCPBuildTools.register(on: server, provider: provider)
            } else {
                for registration in buildRegistrations {
                    await registration.remove()
                }
                buildRegistrations = []
            }
        }
    }

    func stop() async {
        await server.stop()
    }
}

/// Factory building configured `MCP.Server` instances (used by both the HTTP router and in-memory tests).
enum IDEMCPServerFactory {
    static func appVersion() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
    }

    static func makeInstance(
        provider: any IDEMCPWorkspaceProvider,
        permissions: IDEMCPServerPermissions = IDEMCPServerPermissions(),
        taskManager: TaskManager = TaskManager()
    ) async throws -> IDEMCPServerInstance {
        let server = Server(
            info: Implementation(
                name: UmbraMCPConstants.serverName,
                version: appVersion(),
                title: UmbraMCPConstants.serverTitle,
                description: UmbraMCPConstants.serverDescription
            ),
            instructions: """
            Umbra IDE MCP server. Use `list_workspaces` to see open Umbra windows and project folders. \
            Read tools reflect unsaved editor buffers as well as files on disk. Prefer `find_symbol`, \
            `explore_symbol`, `go_to_definition`, `find_usages`, and `hover` for Java, Swift, and TypeScript \
            code intelligence.
            """,
            capabilities: [
                .tools(listChanged: true),
                .resources(listChanged: true),
                .prompts(listChanged: true),
                .completions,
            ],
            configuration: [
                .maximumSubscriptionStreams(32),
            ]
        )
        let instance = IDEMCPServerInstance(server: server, provider: provider, permissions: permissions)
        try await instance.registerInitialCapabilities(taskManager: taskManager)
        return instance
    }
}

/// Bounded concurrency gate keeping bursts of MCP POST calls from starving Umbra's main actor.
actor IDEMCPRequestLimiter {
    let maxConcurrent: Int
    let maxQueued: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(maxConcurrent: Int = 8, maxQueued: Int = 16) {
        self.maxConcurrent = maxConcurrent
        self.maxQueued = maxQueued
    }

    /// Acquires a worker slot. Returns `false` if the wait queue is full or the caller was cancelled.
    func acquire() async -> Bool {
        if active < maxConcurrent {
            active += 1
            return true
        }
        guard waiters.count < maxQueued else {
            return false
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            active = max(0, active - 1)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(returning: false)
    }
}

/// Dual-era Streamable HTTP router serving both `2026-07-28` stateless clients and handshake-era
/// (`2025-11-25`–`2024-11-05`) stateful sessions on `/mcp`, plus `GET /mcp/server-card`.
actor IDEMCPRouter {
    private struct Session {
        let instance: IDEMCPServerInstance
        let transport: StatefulHTTPServerTransport
        var lastUsed = Date()
        var inFlight = 0
    }

    static let maxSessions = 32
    static let idleTimeout: TimeInterval = 600

    private let port: Int
    private let provider: any IDEMCPWorkspaceProvider
    private let taskManager: TaskManager
    private let originValidator: OriginValidator
    private let card: ServerCardResponder
    private let limiter = IDEMCPRequestLimiter(maxConcurrent: 8, maxQueued: 16)
    private let onSessionCountChanged: (@Sendable (Int) -> Void)?

    private var token: String
    private var permissions: IDEMCPServerPermissions
    private var statelessInstance: IDEMCPServerInstance?
    private let statelessTransport: StatelessHTTPServerTransport
    private var sessions: [String: Session] = [:]
    private var pendingSessions = 0
    private var reaperTask: Task<Void, Never>?

    init(
        port: Int,
        token: String,
        permissions: IDEMCPServerPermissions,
        provider: any IDEMCPWorkspaceProvider,
        taskManager: TaskManager = TaskManager(),
        onSessionCountChanged: (@Sendable (Int) -> Void)? = nil
    ) throws {
        self.port = port
        self.token = token
        self.permissions = permissions
        self.provider = provider
        self.taskManager = taskManager
        self.onSessionCountChanged = onSessionCountChanged
        self.originValidator = OriginValidator.localhost(port: port)

        let endpointURL = URL(string: "http://127.0.0.1:\(port)\(UmbraMCPConstants.endpointPath)")!
        self.card = try ServerCardResponder(
            card: ServerCard(
                info: Implementation(
                    name: UmbraMCPConstants.serverName,
                    version: IDEMCPServerFactory.appVersion(),
                    title: UmbraMCPConstants.serverTitle
                ),
                endpoint: endpointURL,
                protocolVersions: Server.Configuration.default.protocolVersions,
                description: UmbraMCPConstants.serverDescription
            ),
            endpointPath: UmbraMCPConstants.endpointPath
        )

        self.statelessTransport = StatelessHTTPServerTransport(
            validators: [
                OriginValidator.localhost(port: port),
                AcceptHeaderValidator(mode: .requiresJSON),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
            ]
        )
    }

    func start() async throws {
        let instance = try await IDEMCPServerFactory.makeInstance(
            provider: provider,
            permissions: permissions,
            taskManager: taskManager
        )
        try await instance.server.start(transport: statelessTransport)
        statelessInstance = instance
        reaperTask = Task { await self.reapIdleSessions() }
    }

    func stop() async {
        reaperTask?.cancel()
        reaperTask = nil
        if let statelessInstance {
            await statelessInstance.stop()
            self.statelessInstance = nil
        }
        let existing = sessions
        sessions.removeAll()
        notifySessionCount()
        for (_, session) in existing {
            await session.instance.stop()
        }
    }

    func currentToken() -> String { token }

    func sessionCount() -> Int { sessions.count }

    /// Rotates the Bearer token and tears down all active stateful sessions so old tokens cannot
    /// continue using an established `Mcp-Session-Id`.
    func rotateToken(to newToken: String) async {
        token = newToken
        let existing = sessions
        sessions.removeAll()
        notifySessionCount()
        for (_, session) in existing {
            await session.instance.stop()
        }
    }

    /// Updates opt-in edit/build permissions across the shared stateless server and every active session.
    func updatePermissions(_ newPermissions: IDEMCPServerPermissions) async {
        permissions = newPermissions
        if let statelessInstance {
            await statelessInstance.apply(permissions: newPermissions)
        }
        for (_, session) in sessions {
            await session.instance.apply(permissions: newPermissions)
        }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // Always enforce loopback Host/Origin checks first.
        let validationContext = HTTPValidationContext(method: request.method)
        if let rejected = originValidator.validate(request, context: validationContext) {
            return rejected
        }

        // Public Server Card (SEP-2127): carries no secrets.
        if let cardResponse = card.response(to: request) {
            return cardResponse
        }

        guard request.path == UmbraMCPConstants.endpointPath else {
            return .error(statusCode: 404, .invalidRequest("Not Found"))
        }

        // Require valid Bearer authentication before touching stateless or stateful MCP routing.
        let authValidator = IDEMCPBearerTokenValidator { [weak self] in
            await self?.currentToken() ?? ""
        }
        if let unauthorized = await authValidator.validate(request, context: validationContext) {
            return unauthorized
        }

        // Limit concurrent POST RPC work so client bursts cannot starve the main actor.
        let acquiredSlot: Bool
        if request.method == "POST" {
            guard await limiter.acquire() else {
                return HTTPResponse(
                    statusCode: 503,
                    headers: [
                        "Content-Type": "application/json",
                        "Retry-After": "1",
                    ],
                    body: .data(Data("{\"error\":\"Umbra MCP server is busy; retry shortly.\"}".utf8))
                )
            }
            acquiredSlot = true
        } else {
            acquiredSlot = false
        }
        defer {
            if acquiredSlot {
                Task { await self.limiter.release() }
            }
        }

        // 2026-07-28 stateless requests route to the shared stateless transport.
        if request.statelessProtocolVersion != nil {
            return await statelessTransport.handleRequest(request)
        }

        // Handshake-era requests with an existing session ID.
        if let sessionID = request.value(forHeader: HTTPHeaderName.sessionID) {
            guard let session = sessions[sessionID] else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            sessions[sessionID]?.lastUsed = Date()
            sessions[sessionID]?.inFlight += 1
            let response = await session.transport.handleRequest(request)
            if request.method == "DELETE", response.statusCode == 200 {
                await closeSession(sessionID)
                return response
            }
            return tracked(response) { await self.finishRequest(sessionID) }
        }

        // No session ID: only a POST `initialize` opens a new handshake session.
        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard sessions.count + pendingSessions < Self.maxSessions else {
            return .error(statusCode: 503, .internalError("Too many active MCP sessions"))
        }

        pendingSessions += 1
        defer { pendingSessions -= 1 }

        let transport = StatefulHTTPServerTransport(
            validators: [
                OriginValidator.localhost(port: port),
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ]
        )

        let instance: IDEMCPServerInstance
        do {
            instance = try await IDEMCPServerFactory.makeInstance(
                provider: provider,
                permissions: permissions,
                taskManager: taskManager
            )
            try await instance.server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("\(error)"))
        }

        let response = await transport.handleRequest(request)
        if let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body {
            sessions[id] = Session(instance: instance, transport: transport, inFlight: 1)
            notifySessionCount()
            return tracked(response) { await self.finishRequest(id) }
        }
        await instance.stop()
        return response
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body,
              let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        return message["method"] as? String == "initialize"
    }

    private nonisolated func tracked(
        _ response: HTTPResponse,
        onEnd: @escaping @Sendable () async -> Void
    ) -> HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await onEnd() }
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onEnd()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finishRequest(_ id: String) {
        guard var session = sessions[id] else { return }
        session.inFlight = max(0, session.inFlight - 1)
        session.lastUsed = Date()
        sessions[id] = session
    }

    private func closeSession(_ id: String) async {
        guard let removed = sessions.removeValue(forKey: id) else { return }
        notifySessionCount()
        await removed.instance.stop()
    }

    private func notifySessionCount() {
        let count = sessions.count
        onSessionCountChanged?(count)
    }

    private func reapIdleSessions() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                break
            }
            for id in Array(sessions.keys) {
                guard let session = sessions[id],
                      session.inFlight == 0,
                      Date().timeIntervalSince(session.lastUsed) > Self.idleTimeout
                else { continue }
                await closeSession(id)
            }
        }
    }
}
