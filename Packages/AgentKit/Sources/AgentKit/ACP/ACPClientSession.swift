import Foundation

/// Host-provided services an ACP agent may call back into (`fs/*`, `terminal/*`).
///
/// AgentKit advertises `clientCapabilities` strictly from which closures are present. The host
/// (Umbra) implements these through its workspace/terminal so unsaved buffers, the project jail,
/// and checkpoint recording keep working. A `nil` closure means "not supported".
public struct ACPHostServices: Sendable {
    public var readTextFile: (@Sendable (ACPReadTextFileRequest) async throws -> String)?
    public var writeTextFile: (@Sendable (ACPWriteTextFileRequest) async throws -> Void)?
    public var createTerminal: (@Sendable (ACPCreateTerminalRequest) async throws -> String)?
    public var terminalOutput: (@Sendable (_ terminalId: String) async throws -> ACPTerminalOutput)?
    public var waitForTerminalExit: (@Sendable (_ terminalId: String) async throws -> ACPTerminalOutput)?
    public var killTerminal: (@Sendable (_ terminalId: String) async throws -> Void)?
    public var releaseTerminal: (@Sendable (_ terminalId: String) async throws -> Void)?
    /// Free-text answers for agent `elicitation/create` forms. `nil` means the host cannot
    /// elicit; the endpoint falls back to dismissing the question. Returning `nil` from the
    /// closure declines the elicitation.
    public var askText: (@Sendable (ACPElicitationPrompt) async -> String?)?

    public init(
        readTextFile: (@Sendable (ACPReadTextFileRequest) async throws -> String)? = nil,
        writeTextFile: (@Sendable (ACPWriteTextFileRequest) async throws -> Void)? = nil,
        createTerminal: (@Sendable (ACPCreateTerminalRequest) async throws -> String)? = nil,
        terminalOutput: (@Sendable (_ terminalId: String) async throws -> ACPTerminalOutput)? = nil,
        waitForTerminalExit: (@Sendable (_ terminalId: String) async throws -> ACPTerminalOutput)? = nil,
        killTerminal: (@Sendable (_ terminalId: String) async throws -> Void)? = nil,
        releaseTerminal: (@Sendable (_ terminalId: String) async throws -> Void)? = nil,
        askText: (@Sendable (ACPElicitationPrompt) async -> String?)? = nil
    ) {
        self.readTextFile = readTextFile
        self.writeTextFile = writeTextFile
        self.createTerminal = createTerminal
        self.terminalOutput = terminalOutput
        self.waitForTerminalExit = waitForTerminalExit
        self.killTerminal = killTerminal
        self.releaseTerminal = releaseTerminal
        self.askText = askText
    }

    public var clientCapabilities: ACPClientCapabilities {
        ACPClientCapabilities(
            fs: ACPFileSystemCapabilities(readTextFile: readTextFile != nil, writeTextFile: writeTextFile != nil),
            terminal: createTerminal != nil,
            elicitationForm: askText != nil)
    }
}

/// An external ACP agent presented with the subset of the `AgentSession` surface Umbra uses:
/// `send`, `stop`, `resolveApproval`, `answerQuestion`, and mode changes. ACP `session/update`
/// notifications are translated to `AgentEvent`, and the prompt response's stop reason becomes
/// exactly one terminal `.runEnded`.
public actor ACPClientSession {
    private let transport: any ACPTransport
    /// Set only for `preferredProtocolVersion: 2`: the wrapper that speaks ACP v2 for this session (`ACPV2Translator`).
    private let v2Translator: ACPV2Translator?
    private let hostServices: ACPHostServices
    private let clientInfo: ACPImplementation?
    private let cwd: String
    private let additionalDirectories: [String]
    private var mcpServers: [JSONValue]
    private let requestTimeout: Duration
    /// How long a permission card may sit unanswered before it is cancelled. Zero waits forever.
    private let permissionTimeout: Duration
    private let authenticationPolicy: ACPAuthenticationPolicy
    /// Provider-specific methods (`cursor/*`). Consulted only for methods this session does not implement.
    private let extensions: [any ACPClientExtension]

    public private(set) var permissionMode: PermissionMode
    public private(set) var permissionRules: PermissionRules

    private var connection: ACPConnection?
    public private(set) var initializeResponse: ACPInitializeResponse?
    public private(set) var sessionId: String?
    public private(set) var modeState: ACPSessionModeState?
    /// The agent's advertised models (`models` in the session response). Nil when it sent none,
    /// in which case `setModel` is never sent.
    public private(set) var modelState: ACPSessionModelState?
    public private(set) var configOptions: [ACPConfigOption] = []
    public private(set) var availableCommands: [String] = []
    /// Told the agent's complete option list whenever it sends `config_option_update`, run or no run.
    /// Kiro advertises its effort levels this way, and changes them with the model.
    private var configOptionsObserver: (@Sendable ([ACPConfigOption]) -> Void)?
    /// Counts `config_option_update`s, so a `set_config_option` answer does not overwrite an update that
    /// was handled while the request was out.
    private var configOptionsRevision = 0

    /// Checkpoints for files this agent writes through `fs/write_text_file`, so Revert Run works.
    nonisolated public let checkpoints: CheckpointLog?
    public private(set) var currentRunID: RunID?

    private var activeContinuation: AsyncStream<AgentEvent>.Continuation?
    private var activeRunTask: Task<Void, Never>?
    private var isRunning = false
    private var runEndedSent = false
    private var stopRequested = false
    private struct ToolCallState {
        var name: String
        var isCommand = false
        var command: String?
        var commandDirectory: String?
        var terminalIDs: [String] = []
        var finished = false
        var reportedEdits: [ReportedFileEdit] = []
        var commandResult: String?
        var commandFailed = false
        /// Whether a run on screen was told this call started (a child's call can outlive a run).
        var announced = false
    }

    /// One call in one session. `owner` is nil for this chat's own session, else the child's id: a
    /// child's tool call ids may repeat its parent's.
    private struct CallKey: Hashable {
        var owner: String?
        var id: String
    }

    /// Whose traffic a `sessionId` names.
    private enum Origin {
        case root
        case child(String)
        case foreign(String)
    }

    /// What a `session/new`, `load` or `resume` in flight has said so far. The connection's reader
    /// writes it and this actor reads it, so it is locked.
    private final class SessionStart: @unchecked Sendable {
        private let lock = NSLock()
        private var id: String?
        private var answered = false
        /// `session/load` replays history before it answers.
        let replays: Bool

        init(requestedID: String?, replays: Bool) {
            id = requestedID
            self.replays = replays
        }

        func answer(_ result: JSONValue) {
            lock.withLock {
                answered = true
                if let new = result["sessionId"]?.stringValue { id = new }
            }
        }

        var sessionID: String? { lock.withLock { id } }
        var isReplaying: Bool { replays && lock.withLock { !answered } }
    }

    public struct ReportedFileEdit: Sendable, Equatable {
        public let path: String
        public let original: String?
        public let written: String
        /// The child session that reported it, nil for the chat's own session.
        public let sessionID: String?

        public init(path: String, original: String?, written: String, sessionID: String? = nil) {
            self.path = path
            self.original = original
            self.written = written
            self.sessionID = sessionID
        }
    }

    public private(set) var reportedFileEdits: [String: ReportedFileEdit] = [:]
    /// The session ids that wrote each path through `fs/write_text_file` in this run.
    public private(set) var fileEffectOwners: [String: Set<String>] = [:]

    private var knownToolCalls: [CallKey: ToolCallState] = [:]
    private var terminalCommands: [String: String] = [:]
    private var terminalDirectories: [String: String] = [:]
    private var terminalOutputs: [String: ACPTerminalOutput] = [:]
    private var activeTerminalIDs: Set<String> = []
    /// Which session created each terminal (nil is the chat's own).
    private var terminalOwners: [String: String?] = [:]

    private let supportsSubagents: Bool
    private var children: [String: SubagentSessionStatus] = [:]
    private var childOrder: [String] = []
    /// The message each child's `lastMessage` is being built from.
    private var childMessageIDs: [String: String] = [:]
    /// Where child traffic goes once a host asked for it; it outlives runs.
    private var childContinuation: AsyncStream<AgentEvent>.Continuation?
    /// Polls children's terminals, which no run's monitor covers once the parent's turn ends.
    private var childTerminalMonitor: Task<Void, Never>?
    private var starting: SessionStart?
    private static let maxChildren = 256
    private static let maxChildFiles = 200
    private static let maxChildMessageLength = 4_096

    private var pendingApprovals: [CallKey: CheckedContinuation<ACPRequestPermissionOutcome, Never>] = [:]
    private var permissionTimeouts: [CallKey: Task<Void, Never>] = [:]
    /// Calls whose permission card timed out in this run.
    private var timedOutCalls: Set<CallKey> = []
    private var pendingOptions: [CallKey: [ACPPermissionOption]] = [:]
    private var pendingSuggestedRules: [CallKey: PermissionRule] = [:]
    /// Questions and plans an extension is waiting on, answered by `answerQuestion` / `resolvePlan`.
    private var pendingQuestions: [String: CheckedContinuation<ACPQuestionOutcome, Never>] = [:]
    private var pendingPlans: [String: CheckedContinuation<PlanDecision?, Never>] = [:]
    private var interactionTimeouts: [String: Task<Void, Never>] = [:]

    public init(
        transport: any ACPTransport,
        hostServices: ACPHostServices = ACPHostServices(),
        cwd: String,
        clientInfo: ACPImplementation? = ACPImplementation(name: "Umbra", version: "1.0"),
        additionalDirectories: [String] = [],
        mcpServers: [JSONValue] = [],
        mode: PermissionMode = .acceptEdits,
        rules: PermissionRules = PermissionRules(),
        requestTimeout: Duration = .seconds(30),
        permissionTimeout: Duration = .seconds(300),
        checkpoints: CheckpointLog? = nil,
        authenticationPolicy: ACPAuthenticationPolicy = .automatic,
        extensions: [any ACPClientExtension] = [],
        supportsSubagents: Bool = false,
        preferredProtocolVersion: Int = acpProtocolVersion
    ) {
        // Opt-in and off by default (P2.4). A v1 agent that is asked for 2 answers 1 and the wrapper steps aside.
        let translator = preferredProtocolVersion >= 2 ? ACPV2Translator(wrapping: transport, requestedVersion: preferredProtocolVersion) : nil
        v2Translator = translator
        self.supportsSubagents = supportsSubagents
        self.authenticationPolicy = authenticationPolicy
        self.extensions = extensions
        self.checkpoints = checkpoints
        self.transport = translator ?? transport
        self.hostServices = hostServices
        self.cwd = cwd
        self.clientInfo = clientInfo
        self.additionalDirectories = additionalDirectories
        self.mcpServers = mcpServers
        self.permissionMode = mode
        self.permissionRules = rules
        self.requestTimeout = requestTimeout
        self.permissionTimeout = permissionTimeout
    }

    public var agentCapabilities: ACPAgentCapabilities? { initializeResponse?.agentCapabilities }
    public var currentModeId: String? { modeState?.currentModeId }
    public var isConnected: Bool { connection != nil && initializeResponse != nil }

    // MARK: - Connection & session setup

    /// The protocol version this connection ended up on: 1 by default, 2 when the host opted in and the agent speaks it,
    /// nil before `connect()` has finished when 2 was asked for.
    nonisolated public var negotiatedProtocolVersion: Int? {
        guard let v2Translator else {
            return acpProtocolVersion
        }
        return v2Translator.negotiatedProtocolVersion
    }

    @discardableResult
    public func connect() async throws -> ACPInitializeResponse {
        if let initializeResponse {
            return initializeResponse
        }
        let connection = ACPConnection(transport: transport)
        self.connection = connection
        let session = self
        await connection.setNotificationHandler { method, params in
            await session.dispatchNotification(method: method, params: params)
        }
        await connection.setRequestHandler { method, params in
            await session.dispatchRequest(method: method, params: params)
        }
        await connection.setCloseHandler { error in
            await session.handleClose(error: error)
        }
        await connection.start()
        forgetChildren()
        var capabilities = hostServices.clientCapabilities
        capabilities.subagents = supportsSubagents
        let request = ACPInitializeRequest(clientCapabilities: capabilities, clientInfo: clientInfo)
        let raw: JSONValue
        do {
            raw = try await connection.request(method: "initialize", params: request.jsonValue, timeout: requestTimeout)
        } catch {
            // Dropping the reference without closing leaves the process running after a timeout.
            await connection.close()
            self.connection = nil
            throw error
        }
        let response = try ACPInitializeResponse(jsonValue: raw)
        guard response.protocolVersion == acpProtocolVersion else {
            await connection.close()
            self.connection = nil
            throw ACPError.unsupportedProtocolVersion(response.protocolVersion)
        }
        initializeResponse = response
        return response
    }

    /// Creates a session, authenticating first if the agent demands it (`-32000` on `session/new`).
    @discardableResult
    public func newSession() async throws -> String {
        if let sessionId {
            return sessionId
        }
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        do {
            return try await startSession(method: "session/new", extra: [:], connection: connection)
        } catch {
            try await authenticateIfAgentDemandsIt(error, connection: connection)
            return try await startSession(method: "session/new", extra: [:], connection: connection)
        }
    }

    @discardableResult
    public func loadSession(id: String) async throws -> String {
        try await restoreSession(id: id, replay: true)
    }

    private func restoreSession(id: String, replay: Bool) async throws -> String {
        let capabilities = try await connect().agentCapabilities
        let method = replay ? "session/load" : "session/resume"
        guard replay ? capabilities.loadSession : capabilities.supportsResume else {
            throw ACPError.agentError(.methodNotFound(method))
        }
        guard let connection else { throw ACPError.notConnected }
        let extra: [String: JSONValue] = ["sessionId": .string(id)]
        do {
            return try await startSession(method: method, extra: extra, connection: connection)
        } catch {
            try await authenticateIfAgentDemandsIt(error, connection: connection)
            return try await startSession(method: method, extra: extra, connection: connection)
        }
    }

    /// `-32000` means "authenticate first" only when the agent advertised a method.
    /// A stale session id, with no method advertised, is returned unchanged.
    private func authenticateIfAgentDemandsIt(_ error: Error, connection: ACPConnection) async throws {
        guard authenticationPolicy == .automatic, case ACPError.agentError(let rpc) = error, rpc.code == -32_000,
              initializeResponse?.authMethods.isEmpty == false else {
            throw error
        }
        try await authenticate(connection: connection)
    }

    /// Runs one advertised auth method because the user asked to sign in. The agent decides what
    /// that does (a stored CLI login, a device code, a browser); the client never sees a credential.
    public func authenticate(methodId: String) async throws {
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        guard initializeResponse?.authMethods.contains(where: { $0.id == methodId }) == true else {
            throw ACPError.agentError(.invalidParams("The agent did not advertise the auth method “\(methodId)”."))
        }
        _ = try await connection.request(
            method: "authenticate", params: .object(["methodId": .string(methodId)]), timeout: requestTimeout)
    }

    private func startSession(method: String, extra: [String: JSONValue], connection: ACPConnection) async throws -> String {
        var params: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ]
        if !additionalDirectories.isEmpty {
            params["additionalDirectories"] = .array(additionalDirectories.map(JSONValue.string))
        }
        for (key, value) in extra { params[key] = value }
        let start = beginStart(requestedID: extra["sessionId"]?.stringValue, replays: method == "session/load")
        defer { if starting === start { starting = nil } }
        let replay: ACPConnection.RequestHandler = { [weak self] method, params in
            guard let self else {
                return .failure(.internalError("Session closed."))
            }
            return await self.dispatchRequest(method: method, params: params, historical: true)
        }
        let raw = try await connection.request(
            method: method, params: .object(params), timeout: requestTimeout,
            replayHandler: start.replays ? replay : nil,
            cancellation: nil
        ) { start.answer($0) }
        let fallback = extra["sessionId"]?.stringValue
        let response = try ACPNewSessionResponse(jsonValue: raw, fallbackSessionID: fallback)
        sessionId = response.sessionId
        if let modes = response.modes { modeState = modes }
        if let models = response.models { modelState = models }
        if !response.configOptions.isEmpty { configOptions = response.configOptions }
        return response.sessionId
    }

    private func authenticate(connection: ACPConnection) async throws {
        guard let method = initializeResponse?.authMethods.first else {
            throw ACPError.agentError(JSONRPCError(code: -32_000, message: "Authentication required, but the agent advertised no auth methods."))
        }
        _ = try await connection.request(
            method: "authenticate", params: .object(["methodId": .string(method.id)]), timeout: requestTimeout)
    }

    public func ensureSession() async throws -> String {
        if let sessionId {
            return sessionId
        }
        return try await newSession()
    }

    /// Resumes a session without replaying history (unlike `loadSession`).
    @discardableResult
    public func resumeSession(id: String) async throws -> String {
        try await restoreSession(id: id, replay: false)
    }

    public func listSessions(cwd: String? = nil, cursor: String? = nil) async throws -> JSONValue {
        guard try await connect().agentCapabilities.supportsList else {
            throw ACPError.agentError(.methodNotFound("session/list"))
        }
        guard let connection else { throw ACPError.notConnected }
        var params: [String: JSONValue] = [:]
        if let cwd { params["cwd"] = .string(cwd) }
        if let cursor { params["cursor"] = .string(cursor) }
        return try await connection.request(method: "session/list", params: .object(params), timeout: requestTimeout)
    }

    public func deleteSession(id: String) async throws {
        guard try await connect().agentCapabilities.supportsDelete else {
            throw ACPError.agentError(.methodNotFound("session/delete"))
        }
        guard let connection else { throw ACPError.notConnected }
        _ = try await connection.request(
            method: "session/delete", params: .object(["sessionId": .string(id)]), timeout: requestTimeout)
        if sessionId == id {
            loseChildren()
            forgetChildren()
            sessionId = nil
        }
    }

    public func closeSession(id: String) async throws {
        guard try await connect().agentCapabilities.supportsClose else {
            throw ACPError.agentError(.methodNotFound("session/close"))
        }
        guard let connection else { throw ACPError.notConnected }
        _ = try await connection.request(
            method: "session/close", params: .object(["sessionId": .string(id)]), timeout: requestTimeout)
        if sessionId == id {
            loseChildren()
            forgetChildren()
            sessionId = nil
        }
    }

    /// Calls `observer` with the agent's option list after each `config_option_update`; nil stops it.
    public func observeConfigOptions(_ observer: (@Sendable ([ACPConfigOption]) -> Void)?) {
        configOptionsObserver = observer
    }

    /// Sets a session config option, returning the agent's complete option list. When the agent sent a
    /// `config_option_update` while the request was out, that update is kept: Kiro answers a model change with
    /// the options as they were and sends the new model's effort levels in an update right after, and the
    /// answer and the update can reach this actor in either order.
    @discardableResult
    public func setConfigOption(sessionId: String, configId: String, value: String) async throws -> [ACPConfigOption] {
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        let revision = configOptionsRevision
        let raw = try await connection.request(
            method: "session/set_config_option",
            params: .object(["sessionId": .string(sessionId), "configId": .string(configId), "value": .string(value)]),
            timeout: requestTimeout)
        guard configOptionsRevision == revision else {
            return configOptions
        }
        let options = (raw["configOptions"]?.arrayValue ?? []).map(ACPConfigOption.init(jsonValue:))
        configOptions = options
        return options
    }

    /// Switches the session model with `session/set_model`. Only a model the agent advertised in
    /// `models` is sent; an agent that advertised none is never asked.
    public func setModel(_ modelId: String) async throws {
        guard let connection else { throw ACPError.notConnected }
        guard let state = modelState, state.availableModels.contains(where: { $0.modelId == modelId }) else {
            throw ACPError.agentError(.invalidParams("The agent did not advertise the model “\(modelId)”."))
        }
        let sessionId = try await ensureSession()
        _ = try await connection.request(
            method: "session/set_model",
            params: .object(["sessionId": .string(sessionId), "modelId": .string(modelId)]),
            timeout: requestTimeout)
        modelState?.currentModelId = modelId
    }

    // MARK: - Prompt turns

    public func send(_ text: String) -> AsyncStream<AgentEvent> {
        send(prompt: [.text(text)])
    }

    public func send(prompt blocks: [ACPContentBlock]) -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        guard !isRunning else {
            continuation.yield(.runEnded(.failed("A run is already in progress.")))
            continuation.finish()
            return stream
        }
        isRunning = true
        runEndedSent = false
        stopRequested = false
        // A child can still be working: its open calls carry over and are announced again.
        knownToolCalls = knownToolCalls.filter { $0.key.owner != nil && !$0.value.finished }.mapValues { existing in
            var call = existing
            call.announced = childContinuation != nil
            return call
        }
        reportedFileEdits = [:]
        fileEffectOwners = [:]
        terminalOwners = terminalOwners.filter { activeTerminalIDs.contains($0.key) }
        terminalCommands = terminalCommands.filter { activeTerminalIDs.contains($0.key) }
        terminalDirectories = terminalDirectories.filter { activeTerminalIDs.contains($0.key) }
        terminalOutputs = terminalOutputs.filter { activeTerminalIDs.contains($0.key) }
        timedOutCalls = []
        activeContinuation = continuation
        let task = Task { [weak self] in
            // A session dropped by its caller still ends the stream, exactly once.
            guard let self else {
                continuation.yield(.runEnded(.stopped))
                continuation.finish()
                return
            }
            await self.runPrompt(blocks: blocks, continuation: continuation)
        }
        activeRunTask = task
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func runPrompt(blocks: [ACPContentBlock], continuation: AsyncStream<AgentEvent>.Continuation) async {
        let runID: RunID
        if let checkpoints { runID = await checkpoints.beginRun(label: "") } else { runID = UUID() }
        currentRunID = runID
        continuation.yield(.runStarted(runID))
        continuation.yield(.stateChanged(.streaming))
        let terminalMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else {
                    return
                }
                await self.refreshTerminalOutput(run: runID)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { terminalMonitor.cancel() }
        do {
            let sessionId = try await ensureSession()
            guard let connection else { throw ACPError.notConnected }
            if Task.isCancelled || stopRequested {
                finishRun(.stopped, continuation: continuation)
                return
            }
            let params: JSONValue = .object([
                "sessionId": .string(sessionId),
                "prompt": .array(blocks.map(\.jsonValue))
            ])
            let raw = try await connection.request(method: "session/prompt", params: params)
            // What the turn spent, so a chat with an external agent counts like any other (a turn the user
            // stopped still spent it). The agent says which model it ran on only through the session's state.
            if let spent = ACPPromptUsage(jsonValue: raw["usage"]) {
                continuation.yield(.usageDetailed(model: currentModelName, usage: spent.tokenUsage))
            }
            let reason = ACPStopReason(raw: raw.string("stopReason"))
            if reason == .cancelled, !stopRequested, !timedOutCalls.isEmpty {
                // Some agents end the whole turn when a permission comes back `cancelled`. Nobody
                // pressed Stop, so say what happened instead of "Stopped.".
                finishRun(.failed(Self.unansweredPermissionEnding), continuation: continuation)
            } else {
                finishRun(stopRequested && reason != .cancelled ? .stopped : reason.runEnding, continuation: continuation)
            }
        } catch is CancellationError {
            finishRun(.stopped, continuation: continuation)
        } catch let error as ACPError {
            // The close handler may run after this, too late to reach the run's stream.
            finishPromptFailure(error, continuation: continuation)
        } catch {
            finishRun(.failed(error.localizedDescription), continuation: continuation)
        }
    }

    private func finishPromptFailure(_ error: ACPError, continuation: AsyncStream<AgentEvent>.Continuation) {
        if case .agentError = error {} else { dropPending() }
        if case .agentError(let rpc) = error {
            finishRun(.failed(rpc.message), continuation: continuation)
        } else if error == .transportClosed {
            finishRun(.failed("The ACP agent disconnected."), continuation: continuation)
        } else {
            finishRun(.failed(error.localizedDescription), continuation: continuation)
        }
    }

    /// The model the session runs on now: from `models`, else a config option of the `model` category. Empty
    /// when the agent advertised neither.
    private var currentModelName: String {
        if let current = modelState?.currentModelId, !current.isEmpty {
            return current
        }
        let option = configOptions.first { $0.category == "model" || ($0.category == nil && $0.id.lowercased() == "model") }
        return option?.currentValueDescription ?? ""
    }

    private func finishRun(_ ending: RunEnding, continuation: AsyncStream<AgentEvent>.Continuation) {
        guard !runEndedSent else {
            return
        }
        runEndedSent = true
        isRunning = false
        activeRunTask = nil
        if activeContinuation != nil { activeContinuation = nil }
        continuation.yield(.stateChanged(.idle))
        continuation.yield(.runEnded(ending))
        continuation.finish()
    }

    /// Sends `session/cancel`, answers pending permissions as cancelled, and (via the agent's
    /// `cancelled` prompt response) ends the run with `.stopped`. A child's requests and terminals are
    /// left alone: cancelling the parent does not cancel them.
    public func stop() async {
        stopRequested = true
        cancelApprovals { $0.owner == nil }
        cancelInteractions()
        if let kill = hostServices.killTerminal {
            for id in activeTerminalIDs where (terminalOwners[id]) == nil { try? await kill(id) }
        }
        guard let connection, let sessionId else {
            return
        }
        try? await connection.notify(method: "session/cancel", params: .object(["sessionId": .string(sessionId)]))
    }

    /// Cancels one child's work, leaving its siblings and parent running. Ignored unless the agent
    /// currently says the child can be cancelled. The agent confirms with the child's next state.
    public func stopChild(sessionID: String) async {
        guard let child = children[sessionID], child.isLive, child.canCancel, let connection else {
            return
        }
        cancelApprovals { $0.owner == sessionID }
        if let kill = hostServices.killTerminal {
            for id in activeTerminalIDs where (terminalOwners[id]) == sessionID { try? await kill(id) }
        }
        try? await connection.notify(method: "session/cancel", params: .object(["sessionId": .string(sessionID)]))
    }

    public var stoppableTerminalCalls: Set<String> {
        guard hostServices.killTerminal != nil else {
            return []
        }
        return Set(knownToolCalls.compactMap { key, call in
            key.owner == nil && !call.finished && call.terminalIDs.contains { terminalID in
                activeTerminalIDs.contains(terminalID)
                    && terminalOutputs[terminalID]?.exitCode == nil && terminalOutputs[terminalID]?.signal == nil
            } ? key.id : nil
        })
    }

    /// The tool call that shows each of the chat's own terminals, by terminal id, so a host that keeps
    /// its terminals apart from the transcript can point from one to the other.
    public var terminalCallIDs: [String: String] {
        var calls: [String: String] = [:]
        for (key, call) in knownToolCalls where key.owner == nil {
            for id in call.terminalIDs { calls[id] = key.id }
        }
        return calls
    }

    public func stopTerminals(for callID: String) async {
        guard stoppableTerminalCalls.contains(callID), let kill = hostServices.killTerminal,
              let terminals = knownToolCalls[CallKey(owner: nil, id: callID)]?.terminalIDs else { return }
        for id in terminals where activeTerminalIDs.contains(id) { try? await kill(id) }
    }

    /// Hard stop: closes the transport. The run ends with `.failed` via the close handler.
    public func close() async {
        await stop()
        dropPending()
        childTerminalMonitor?.cancel()
        childTerminalMonitor = nil
        childContinuation?.finish()
        childContinuation = nil
        configOptionsObserver = nil
        if let connection {
            await connection.setRequestHandler(nil)
            await connection.setNotificationHandler(nil)
            await connection.setCloseHandler(nil)
            await connection.close()
        }
        connection = nil
        sessionId = nil
        initializeResponse = nil
        await releaseHostTerminals()
    }

    // MARK: - Approvals

    public func resolveApproval(callID: String, decision: ApprovalDecision) {
        resolve(CallKey(owner: nil, id: callID), decision: decision)
    }

    /// Answers a card a child raised (`.subagent(id: childSessionID, event: .approvalRequested)`).
    public func resolveApproval(callID: String, childSessionID: String, decision: ApprovalDecision) {
        resolve(CallKey(owner: childSessionID, id: callID), decision: decision)
    }

    private func resolve(_ key: CallKey, decision: ApprovalDecision) {
        guard let options = pendingOptions[key] else {
            return
        }
        let outcome: ACPRequestPermissionOutcome
        switch decision {
        case .approve, .approveEditing:
            if let option = options.first(where: { $0.kind == .allowOnce }) ?? options.first(where: { $0.kind.isAllow }) ?? options.first {
                outcome = .selected(optionId: option.optionId)
                recordAllowAlwaysIfNeeded(key, option: option)
            } else {
                outcome = .cancelled
            }
        case .deny:
            if let option = options.first(where: { $0.kind == .rejectOnce }) ?? options.first(where: { $0.kind.isReject }) {
                outcome = .selected(optionId: option.optionId)
            } else {
                outcome = .cancelled
            }
        }
        resumeApproval(key, outcome: outcome)
    }

    /// Selects a specific permission option by id (e.g. an "allow always" button).
    public func resolvePermission(callID: String, optionId: String) {
        resolvePermission(CallKey(owner: nil, id: callID), optionId: optionId)
    }

    public func resolvePermission(callID: String, childSessionID: String, optionId: String) {
        resolvePermission(CallKey(owner: childSessionID, id: callID), optionId: optionId)
    }

    private func resolvePermission(_ key: CallKey, optionId: String) {
        guard let options = pendingOptions[key], let option = options.first(where: { $0.optionId == optionId }) else {
            return
        }
        recordAllowAlwaysIfNeeded(key, option: option)
        resumeApproval(key, outcome: .selected(optionId: optionId))
    }

    private func recordAllowAlwaysIfNeeded(_ key: CallKey, option: ACPPermissionOption) {
        guard option.kind == .allowAlways, let rule = pendingSuggestedRules[key] else {
            return
        }
        permissionRules.add(rule, to: .allow)
    }

    @discardableResult
    private func resumeApproval(_ key: CallKey, outcome: ACPRequestPermissionOutcome) -> Bool {
        permissionTimeouts.removeValue(forKey: key)?.cancel()
        guard let continuation = pendingApprovals.removeValue(forKey: key) else {
            return false
        }
        pendingOptions.removeValue(forKey: key)
        pendingSuggestedRules.removeValue(forKey: key)
        sink(for: key.owner)?.yield(Self.wrapped(.stateChanged(.streaming), owner: key.owner))
        continuation.resume(returning: outcome)
        return true
    }

    /// Answers every matching card `cancelled` and finishes its call.
    private func cancelApprovals(where matches: (CallKey) -> Bool) {
        let keys = pendingApprovals.keys.filter(matches)
        finishUnansweredCalls(keys)
        for key in keys {
            permissionTimeouts.removeValue(forKey: key)?.cancel()
            pendingOptions.removeValue(forKey: key)
            pendingSuggestedRules.removeValue(forKey: key)
            pendingApprovals.removeValue(forKey: key)?.resume(returning: .cancelled)
        }
    }

    public var awaitingApproval: [String] { pendingApprovals.keys.filter { $0.owner == nil }.map(\.id) }

    public func awaitingApproval(childSessionID: String) -> [String] {
        pendingApprovals.keys.filter { $0.owner == childSessionID }.map(\.id)
    }

    /// The stream `owner`'s events go to: a child's to `childEvents()` when the host asked for it.
    private func sink(
        for owner: String?, run: AsyncStream<AgentEvent>.Continuation? = nil
    ) -> AsyncStream<AgentEvent>.Continuation? {
        let run = run ?? activeContinuation
        // A child's replayed history stays off the child stream: the host has its own copy of it.
        if owner == nil {
            return run
        }
        return starting?.isReplaying == true ? nil : childContinuation ?? run
    }

    /// A child's events reach the host wrapped with its session id.
    private static func wrapped(_ event: AgentEvent, owner: String?) -> AgentEvent {
        owner.map { .subagent(id: $0, event: event) } ?? event
    }

    static let permissionTimedOutNote = "Permission request timed out. The tool was not run."
    static let permissionCancelledNote = "Cancelled before it was answered. The tool was not run."
    static let unansweredPermissionEnding = "A permission request was not answered in time, so the agent ended its turn. Nothing was run."

    /// Finishes the tool call of each card nobody will answer now (Stop, a disconnect), so the
    /// host clears it and the transcript says why. Some agents send their own update afterwards;
    /// others never do, and the card would stay with live buttons.
    private func finishUnansweredCalls(_ keys: some Sequence<CallKey>) {
        for key in keys {
            sink(for: key.owner)?.yield(Self.wrapped(.toolCallFinished(
                id: key.id, name: knownToolCalls[key]?.name ?? "tool",
                output: ToolOutput(Self.permissionCancelledNote, isError: true)), owner: key.owner))
        }
    }

    /// What a finished tool call shows. A call whose permission timed out keeps saying so when the
    /// agent reports the call afterwards, instead of the agent's own text replacing the reason.
    private func finishedOutput(_ key: CallKey, text: String, isError: Bool) -> ToolOutput {
        guard timedOutCalls.contains(key) else {
            return ToolOutput(text, isError: isError)
        }
        return ToolOutput(Self.permissionTimedOutNote + (text.isEmpty ? "" : "\n" + text), isError: true)
    }

    /// Answers a question an extension asked (`askQuestion`); `nil` skips it. A late or unknown
    /// answer is ignored, matching `AgentSession.answerQuestion`.
    public func answerQuestion(callID: String, answer: String?) {
        interactionTimeouts.removeValue(forKey: callID)?.cancel()
        guard let continuation = pendingQuestions.removeValue(forKey: callID) else {
            return
        }
        activeContinuation?.yield(.stateChanged(.streaming))
        continuation.resume(returning: answer.map(ACPQuestionOutcome.answered) ?? .skipped)
    }

    /// Answers a plan an extension proposed (`proposePlan`). A late or unknown decision is ignored.
    public func resolvePlan(callID: String, decision: PlanDecision) {
        interactionTimeouts.removeValue(forKey: callID)?.cancel()
        guard let continuation = pendingPlans.removeValue(forKey: callID) else {
            return
        }
        activeContinuation?.yield(.stateChanged(.streaming))
        continuation.resume(returning: decision)
    }

    public var awaitingInteraction: [String] { Array(pendingQuestions.keys) + Array(pendingPlans.keys) }

    // MARK: - Extension surface

    /// Yields an event into the running prompt turn. Dropped when no run is on screen.
    public func emit(_ event: AgentEvent) {
        activeContinuation?.yield(event)
    }

    /// Starts a tool row for a call the agent described through an extension, unless the call is
    /// already known from a standard `tool_call` update (an extension method often carries the id of
    /// a call the agent also reports normally). Arguments are shown only for a new row.
    public func emitToolCall(id: String, name: String, arguments: JSONValue? = nil) {
        let key = CallKey(owner: nil, id: id)
        guard knownToolCalls[key] == nil else {
            return
        }
        knownToolCalls[key] = ToolCallState(name: name)
        activeContinuation?.yield(.toolCallStarted(id: id, name: name))
        if let arguments, let text = try? arguments.serialized() {
            activeContinuation?.yield(.toolCallArguments(id: id, name: name, arguments: text))
        }
    }

    /// Finishes a tool row an extension started.
    public func finishToolCall(id: String, output: String, isError: Bool = false) {
        activeContinuation?.yield(.toolCallFinished(
            id: id, name: knownToolCalls[CallKey(owner: nil, id: id)]?.name ?? "tool",
            output: ToolOutput(output, isError: isError)))
    }

    /// Shows a question card on the call's row and waits for `answerQuestion`. Always returns: Stop,
    /// a disconnect and `permissionTimeout` answer `.cancelled`, and with no run on screen (nobody
    /// could see the card) it is `.cancelled` at once.
    public func askQuestion(callID: String, title: String, question: String, options: [String]) async -> ACPQuestionOutcome {
        guard activeContinuation != nil, !stopRequested, pendingQuestions[callID] == nil else {
            return .cancelled
        }
        emitToolCall(id: callID, name: title)
        activeContinuation?.yield(.stateChanged(.awaitingAnswer(callID: callID)))
        activeContinuation?.yield(.questionAsked(UserQuestion(callID: callID, question: question, options: options)))
        return await withCheckedContinuation { continuation in
            pendingQuestions[callID] = continuation
            armInteractionTimeout(callID: callID)
        }
    }

    /// Shows a plan card on the call's row and waits for `resolvePlan`. `nil` means nobody decided
    /// (Stop, a disconnect, the timeout, or no run on screen).
    public func proposePlan(callID: String, title: String, plan: String) async -> PlanDecision? {
        guard activeContinuation != nil, !stopRequested, pendingPlans[callID] == nil else {
            return nil
        }
        emitToolCall(id: callID, name: title)
        activeContinuation?.yield(.stateChanged(.awaitingPlanApproval(callID: callID)))
        activeContinuation?.yield(.planProposed(callID: callID, plan: plan))
        return await withCheckedContinuation { continuation in
            pendingPlans[callID] = continuation
            armInteractionTimeout(callID: callID)
        }
    }

    private func armInteractionTimeout(callID: String) {
        guard permissionTimeout > .zero else {
            return
        }
        interactionTimeouts[callID] = Task {
            try? await Task.sleep(for: permissionTimeout)
            guard !Task.isCancelled else {
                return
            }
            self.expireInteraction(callID: callID)
        }
    }

    private func expireInteraction(callID: String) {
        interactionTimeouts.removeValue(forKey: callID)
        let question = pendingQuestions.removeValue(forKey: callID)
        let plan = pendingPlans.removeValue(forKey: callID)
        guard question != nil || plan != nil else {
            return
        }
        activeContinuation?.yield(.toolCallFinished(
            id: callID, name: knownToolCalls[CallKey(owner: nil, id: callID)]?.name ?? "tool",
            output: ToolOutput(Self.interactionTimedOutNote, isError: true)))
        activeContinuation?.yield(.stateChanged(.streaming))
        question?.resume(returning: .cancelled)
        plan?.resume(returning: nil)
    }

    /// Stop and a disconnect: every open question or plan card is finished and answered as cancelled.
    private func cancelInteractions() {
        for task in interactionTimeouts.values { task.cancel() }
        interactionTimeouts = [:]
        let questions = pendingQuestions
        let plans = pendingPlans
        pendingQuestions = [:]
        pendingPlans = [:]
        finishUnansweredCalls((Array(questions.keys) + Array(plans.keys)).map { CallKey(owner: nil, id: $0) })
        for (_, continuation) in questions { continuation.resume(returning: .cancelled) }
        for (_, continuation) in plans { continuation.resume(returning: nil) }
    }

    static let interactionTimedOutNote = "Nobody answered in time, so the agent was told it was cancelled."

    // MARK: - Modes

    /// Sets Umbra's local permission mode. This gates host `fs`/`terminal` effects only; it is
    /// deliberately separate from the agent's own mode list.
    public func setMode(_ mode: PermissionMode) { permissionMode = mode }

    public func setRules(_ rules: PermissionRules) { permissionRules = rules }

    /// The MCP servers the next `session/new` or `session/load` lists. A session already made keeps its own.
    public func setMCPServers(_ servers: [JSONValue]) { mcpServers = servers }

    /// Switches the agent's mode via `session/set_mode`.
    public func setAgentMode(_ modeId: String) async throws {
        guard let connection else { throw ACPError.notConnected }
        let sessionId = try await ensureSession()
        _ = try await connection.request(
            method: "session/set_mode",
            params: .object(["sessionId": .string(sessionId), "modeId": .string(modeId)]),
            timeout: requestTimeout)
        if var state = modeState {
            state.currentModeId = modeId
            modeState = state
        }
    }

    // MARK: - Agent -> client dispatch

    private func handleClose(error: ACPError?) async {
        connection = nil
        sessionId = nil
        initializeResponse = nil
        dropPending()
        await releaseHostTerminals()
        if let continuation = activeContinuation {
            let message = error.map { "The ACP agent disconnected: \($0.localizedDescription)" } ?? "The ACP agent disconnected."
            finishRun(.failed(message), continuation: continuation)
        }
    }

    /// Nobody can answer the agent any more: every card is cancelled and no child's last report stays
    /// confirmed. Safe to call twice.
    private func dropPending() {
        cancelApprovals { _ in true }
        cancelInteractions()
        loseChildren()
    }

    private func releaseHostTerminals() async {
        let ids = activeTerminalIDs
        activeTerminalIDs.removeAll()
        if let release = hostServices.releaseTerminal {
            for id in ids { try? await release(id) }
        }
    }

    private func dispatchNotification(method: String, params: JSONValue?) async {
        if method != "session/update" {
            await dispatchOtherNotification(method: method, params: params)
            return
        }
        guard let params else {
            return
        }
        var owner: String?
        // Before there is a session to compare with, the traffic can only be the chat's own.
        if rootSessionID != nil {
            switch origin(of: params.string("sessionId")) {
            case .root:
                break
            case .child(let id):
                owner = id
            case .foreign:
                return
            }
        }
        guard let updateValue = params["update"] else {
            return
        }
        let update = ACPSessionUpdate(jsonValue: updateValue)
        // Umbra already restored the transcript. Do not bind historical tools to live terminals,
        // reuse their call IDs or record old diffs as changes from the next turn.
        if starting?.isReplaying == true {
            switch update {
            case .toolCall, .toolCallUpdate:
                return
            default:
                break
            }
        }
        await applyUpdate(update, owner: owner)
    }

    private func dispatchOtherNotification(method: String, params: JSONValue?) async {
        guard starting?.isReplaying != true else {
            return
        }
        // Another session's extension traffic is not this chat's.
        if let other = params?.string("sessionId"), let sessionId, other != sessionId {
            return
        }
        if let handler = extensions.first(where: { $0.handles(method: method) }) {
            await handler.handleNotification(method: method, params: params, session: self)
        }
    }

    private var rootSessionID: String? { starting?.sessionID ?? sessionId }

    private func origin(of id: String?) -> Origin {
        guard let id, !id.isEmpty else {
            return .root
        }
        if id == rootSessionID {
            return .root
        }
        return children[id] != nil ? .child(id) : .foreign(id)
    }

    private func applyUpdate(_ update: ACPSessionUpdate, owner: String?) async {
        let continuation = activeContinuation
        func emit(_ event: AgentEvent) { sink(for: owner, run: continuation)?.yield(Self.wrapped(event, owner: owner)) }
        switch update {
        case .agentMessageChunk(let block):
            if let text = block.textValue, !text.isEmpty { emit(.textDelta(text)) }
        case .agentThoughtChunk(let block):
            if let text = block.textValue, !text.isEmpty { emit(.reasoningDelta(text)) }
        case .userMessageChunk:
            break
        case .toolCall(let call):
            let key = CallKey(owner: owner, id: call.toolCallId)
            let name = updateToolCall(key, patch: ToolCallPatch(
                name: call.displayName, kind: call.kind, input: call.rawInput,
                output: call.rawOutput, content: call.content))
            await refreshFinishingTerminals(key, status: call.status)
            emitToolContent(key, name: name, content: call.content, status: call.status,
                            continuation: sink(for: owner, run: continuation))
        case .toolCallUpdate(let update):
            let key = CallKey(owner: owner, id: update.toolCallId)
            let name = updateToolCall(key, patch: ToolCallPatch(
                name: update.displayName, kind: update.kind, input: update.rawInput,
                output: update.rawOutput, content: update.content ?? []))
            await refreshFinishingTerminals(key, status: update.status)
            if let content = update.content {
                emitToolContent(key, name: name, content: content, status: update.status,
                                continuation: sink(for: owner, run: continuation))
            } else if let status = update.status, status == .completed || status == .failed {
                finishToolState(key, status: status)
                let text = update.rawOutput.flatMap { value -> String? in
                    if ACPToolCall.isCommandName(name), let log = value.string("output_for_prompt") ?? value.string("output") {
                        return log
                    }
                    return value.stringValue ?? (try? value.serialized())
                } ?? terminalText(knownToolCalls[key]?.terminalIDs ?? [])
                emit(.toolCallFinished(
                    id: key.id, name: name, output: commandAwareOutput(key, text: text, failed: status == .failed)))
            }
        case .plan(let entries):
            emit(.todosUpdated(entries.map(\.todoItem)))
        case .usageUpdate(let usage):
            emit(.usage(usage.tokenUsage))
        case .currentModeUpdate(let modeId):
            guard owner == nil else { break }
            if var state = modeState { state.currentModeId = modeId; modeState = state }
            emit(.stateChanged(.streaming))
        case .configOptionUpdate(let options):
            guard owner == nil else { break }
            configOptions = options
            configOptionsRevision += 1
            configOptionsObserver?(options)
        case .availableCommands(let commands):
            guard owner == nil else { break }
            availableCommands = commands
        case .sessionInfoUpdate(let info):
            guard let owner, var child = children[owner], let title = info["title"] else { break }
            child.title = title.stringValue
            store(child)
        case .subagentUpdate(let patch):
            applySubagentUpdate(patch, parent: owner ?? rootSessionID)
        case .sessionMessage(let message):
            applySessionMessage(message, owner: owner, appending: false)
        case .sessionMessageChunk(let message):
            applySessionMessage(message, owner: owner, appending: true)
        case .unknown:
            break
        }
    }

    // MARK: - Child sessions

    /// The child sessions this connection has announced, in the order it announced them.
    public var childSessions: [SubagentSessionStatus] { childOrder.compactMap { children[$0] } }

    /// Every child event (`.subagentSession` and `.subagent`), run or no run, until `close()`. A child
    /// can outlive the parent's turn, so a host that shows children reads this: once asked for, child
    /// traffic is no longer on the streams `send` returns, and a child can ask for permission at any time.
    /// Ask before the first prompt. One reader; asking again ends the earlier stream.
    public func childEvents() -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        childContinuation?.finish()
        childContinuation = continuation
        return stream
    }

    private func applySubagentUpdate(_ patch: ACPSubagentUpdate, parent: String?) {
        let id = patch.sessionId
        guard supportsSubagents, let parent, !id.isEmpty, id != rootSessionID, id != parent else {
            return
        }
        let existing = children[id]
        // A child never moves, which also rules out a cycle.
        if let existing, existing.parentID != parent {
            return
        }
        if existing == nil, childOrder.count >= Self.maxChildren {
            return
        }
        var child = existing ?? SubagentSessionStatus(id: id, parentID: parent)
        applyRecordedFields(&child, from: patch)
        // Replayed history says what was, not what can be done now.
        let replayed = starting?.isReplaying == true
        if !replayed {
            child.isLive = true
            if let capabilities = patch.capabilities { child.canCancel = capabilities["cancel"]?.objectValue != nil }
            if let state = patch.state { child.activity = Self.activity(from: state) }
        }
        if existing == nil { childOrder.append(id) }
        store(child)
        if !replayed, patch.state != nil, case .idle(let reason, _) = child.activity, reason == "cancelled" {
            finishCancelledChild(id)
        }
    }

    private func applyRecordedFields(_ child: inout SubagentSessionStatus, from patch: ACPSubagentUpdate) {
        if let title = patch.title { child.title = title.stringValue }
        if let description = patch.description { child.description = description.stringValue }
        if let directory = patch.cwd { child.cwd = directory.stringValue }
        if let directories = patch.additionalDirectories {
            child.additionalDirectories = directories.arrayValue?.compactMap(\.stringValue) ?? []
        }
    }

    private static func activity(from state: JSONValue) -> SubagentSessionStatus.Activity? {
        guard let name = state.string("state") else {
            return nil
        }
        return switch name {
        case "running":
            .running
        case "requires_action":
            .requiresAction
        case "idle":
            .idle(stopReason: state.string("stopReason"), error: state["error"]?.string("message"))
        case "unknown":
            .unknown
        default:
            .other(name)
        }
    }

    /// The child's work was cancelled: its open cards are answered and its open calls closed.
    private func finishCancelledChild(_ id: String) {
        let asked = Set(pendingApprovals.keys.filter { $0.owner == id })
        cancelApprovals { $0.owner == id }
        for (key, call) in knownToolCalls where key.owner == id && !call.finished && !asked.contains(key) {
            knownToolCalls[key]?.finished = true
            sink(for: id)?.yield(Self.wrapped(
                .toolCallFinished(id: key.id, name: call.name, output: ToolOutput("Cancelled.", isError: true)),
                owner: id))
        }
    }

    /// Keeps the latest message another session sent the child. The sender's own copy of it is ignored.
    private func applySessionMessage(_ message: ACPSessionMessage, owner: String?, appending: Bool) {
        guard let owner, var child = children[owner], !message.messageId.isEmpty else {
            return
        }
        if childMessageIDs[owner] != message.messageId {
            guard !appending, message.recipientSessionId?.stringValue == owner else {
                return
            }
            childMessageIDs[owner] = message.messageId
            child.lastMessage = nil
        }
        if let text = message.text {
            let whole = appending ? (child.lastMessage ?? "") + text : text
            child.lastMessage = whole.isEmpty ? nil : String(whole.prefix(Self.maxChildMessageLength))
        }
        store(child)
    }

    private func linkChildren(to key: CallKey, content: [ACPToolCallContent]) {
        for case .session(let id) in content {
            guard var child = children[id], child.linkedCallID == nil,
                  child.parentID == (key.owner ?? rootSessionID) else { continue }
            child.linkedCallID = key.id
            store(child)
        }
    }

    private func store(_ child: SubagentSessionStatus) {
        guard children[child.id] != child else {
            return
        }
        children[child.id] = child
        (childContinuation ?? activeContinuation)?.yield(.subagentSession(child))
    }

    private func recordFiles(_ paths: [String], child id: String?) {
        guard let id, var child = children[id] else {
            return
        }
        for path in paths where !child.changedFiles.contains(path) && child.changedFiles.count < Self.maxChildFiles {
            child.changedFiles.append(path)
        }
        store(child)
    }

    private func loseChildren() {
        cancelApprovals { $0.owner != nil }
        for var child in childSessions {
            child.isLive = false
            child.canCancel = false
            child.activity = .unknown
            store(child)
        }
    }

    private func forgetChildren() {
        children = [:]
        childOrder = []
        childMessageIDs = [:]
    }

    /// Loading or resuming the same session keeps who the children are, not what they were allowed or
    /// doing. Any other session starts with none.
    private func beginStart(requestedID: String?, replays: Bool) -> SessionStart {
        if let requestedID, requestedID == sessionId {
            for var child in childSessions {
                child.isLive = false
                child.canCancel = false
                child.activity = nil
                store(child)
            }
        } else {
            cancelApprovals { $0.owner != nil }
            forgetChildren()
        }
        let start = SessionStart(requestedID: requestedID, replays: replays)
        starting = start
        return start
    }

    private struct ToolCallPatch {
        var name: String?
        var kind: ACPToolKind?
        var input: JSONValue?
        var output: JSONValue?
        var content: [ACPToolCallContent]
    }

    private func updateToolCall(_ key: CallKey, patch: ToolCallPatch) -> String {
        let id = key.id
        let previous = knownToolCalls[key]
        var call = previous ?? ToolCallState(name: patch.name ?? "tool")
        var arguments = patch.input == .null ? nil : patch.input
        let terminalIDs = patch.content.compactMap { item -> String? in
            guard case .terminal(let terminalID) = item, terminalCommands[terminalID] != nil,
                  (terminalOwners[terminalID]) == key.owner else { return nil }
            return terminalID
        }
        if !terminalIDs.isEmpty { call.terminalIDs = terminalIDs }
        let edits = patch.content.compactMap { item -> ReportedFileEdit? in
            guard case let .diff(path, original, written) = item, !path.isEmpty else {
                return nil
            }
            return ReportedFileEdit(path: path, original: original, written: written, sessionID: key.owner)
        }
        if !edits.isEmpty { call.reportedEdits = edits }
        applyCommand(to: &call, patch: patch, previous: previous, arguments: &arguments)
        let announces = previous == nil || (key.owner != nil && previous?.announced == false)
        call.announced = sink(for: key.owner) != nil
        knownToolCalls[key] = call
        func emit(_ event: AgentEvent) { sink(for: key.owner)?.yield(Self.wrapped(event, owner: key.owner)) }
        if announces { emit(.toolCallStarted(id: id, name: call.name)) }
        if let arguments, let text = try? arguments.serialized() {
            emit(.toolCallArguments(id: id, name: call.name, arguments: text))
        }
        if previous?.terminalIDs != call.terminalIDs, !call.terminalIDs.isEmpty {
            let text = terminalText(call.terminalIDs)
            if !text.isEmpty { emit(.toolCallOutputSnapshot(id: id, text: text)) }
        }
        linkChildren(to: key, content: patch.content)
        return call.name
    }

    private func applyCommand(
        to call: inout ToolCallState, patch: ToolCallPatch, previous: ToolCallState?, arguments: inout JSONValue?
    ) {
        let terminalCommand = call.terminalIDs.lazy.compactMap { self.terminalCommands[$0] }.first
        call.isCommand = call.isCommand || patch.kind == .execute || ACPToolCall.isCommandName(patch.name ?? call.name)
            || terminalCommand != nil
        if call.isCommand {
            if let result = Self.commandResult(from: patch.output) {
                call.commandResult = result.text
                call.commandFailed = result.failed
            }
            call.command = terminalCommand ?? Self.commandLine(from: patch.output) ?? Self.commandLine(from: patch.input)
                ?? call.command
            let directory = patch.output?.string("current_dir") ?? patch.input?.string("cwd") ?? patch.input?.string("workdir")
            let terminalDirectory = call.terminalIDs.first.flatMap { terminalDirectories[$0] }
            call.commandDirectory = terminalDirectory ?? directory.flatMap { $0.isEmpty ? nil : $0 } ?? call.commandDirectory
            if let command = call.command,
               command != previous?.command || arguments != nil || call.commandDirectory != previous?.commandDirectory {
                call.name = "run_command"
                var object = arguments?.objectValue ?? [:]
                object["command"] = .string(command)
                if let directory = call.commandDirectory { object["cwd"] = .string(directory) }
                arguments = .object(object)
            }
        }
    }

    private static func commandLine(from value: JSONValue?) -> String? {
        if let argv = value?["command"]?.arrayValue?.compactMap(\.stringValue), let command = argv.first, !command.isEmpty {
            return ACPCreateTerminalRequest.commandLine(command, args: Array(argv.dropFirst()))
        }
        guard let command = value?.string("command"), !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let args = value?["args"]?.arrayValue?.compactMap(\.stringValue), !args.isEmpty {
            return ACPCreateTerminalRequest.commandLine(command, args: args)
        }
        return command
    }

    private func emitToolContent(
        _ key: CallKey, name: String, content: [ACPToolCallContent],
        status: ACPToolCallStatus?, continuation: AsyncStream<AgentEvent>.Continuation?
    ) {
        guard let continuation else {
            return
        }
        let text = content.compactMap { item -> String? in
            if case .terminal(let terminalID) = item, terminalCommands[terminalID] != nil {
                return nil
            }
            return item.textValue
        }.joined(separator: "\n")
        switch status {
        case .completed, .failed:
            finishToolState(key, status: status)
            let logs = terminalText(knownToolCalls[key]?.terminalIDs ?? [])
            let result = [text, logs].filter { !$0.isEmpty }.joined(separator: "\n")
            continuation.yield(Self.wrapped(
                .toolCallFinished(
                    id: key.id,
                    name: name,
                    output: commandAwareOutput(key, text: result, failed: status == .failed)),
                owner: key.owner))
        case .inProgress:
            if !text.isEmpty {
                continuation.yield(Self.wrapped(.toolCallOutput(id: key.id, chunk: text), owner: key.owner))
            }
        case .pending, nil:
            break
        }
    }

    private static func commandResult(from output: JSONValue?) -> (text: String, failed: Bool)? {
        guard let output else {
            return nil
        }
        if output["timed_out"]?.boolValue == true {
            return ("Timed out", true)
        }
        if output["cancelled"]?.boolValue == true {
            return ("Cancelled", true)
        }
        if let signal = output.int("signal"), signal > 0 {
            return ("Stopped by signal \(signal)", true)
        }
        if let code = output.int("exit_code") ?? output.int("exitCode") {
            return ("Exit code \(code)", code != 0)
        }
        return nil
    }

    private func commandAwareOutput(_ key: CallKey, text: String, failed: Bool) -> ToolOutput {
        let call = knownToolCalls[key]
        var result = text
        if let verdict = call?.commandResult, !result.hasSuffix(verdict) {
            result = result.isEmpty ? verdict : result + (result.hasSuffix("\n") ? "" : "\n") + verdict
        }
        return finishedOutput(key, text: result, isError: failed || call?.commandFailed == true || terminalFailed(for: key))
    }

    private func terminalFailed(for key: CallKey) -> Bool {
        knownToolCalls[key]?.terminalIDs.contains { id in
            guard let output = terminalOutputs[id] else {
                return false
            }
            return output.signal != nil || (output.exitCode ?? 0) != 0
        } ?? false
    }

    private func finishToolState(_ key: CallKey, status: ACPToolCallStatus?) {
        guard let call = knownToolCalls[key], !call.finished else {
            return
        }
        knownToolCalls[key]?.finished = true
        guard status == .completed else {
            return
        }
        recordFiles(call.reportedEdits.map(\.path), child: key.owner)
        for edit in call.reportedEdits {
            if let previous = reportedFileEdits[edit.path], previous.written == edit.original {
                reportedFileEdits[edit.path] = ReportedFileEdit(
                    path: edit.path, original: previous.original, written: edit.written, sessionID: edit.sessionID)
            } else {
                reportedFileEdits[edit.path] = edit
            }
        }
    }

    private func terminalText(_ ids: [String]) -> String {
        ids.compactMap { id in
            terminalOutputs[id].map { output in
                var lines = output.output.isEmpty ? [] : [output.output]
                if let status = output.exitCode { lines.append("Exit code \(status)") }
                if let signal = output.signal { lines.append("Stopped by signal \(signal)") }
                if output.truncated { lines.insert("Earlier output omitted.", at: 0) }
                return lines.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    private func refreshTerminalOutput(run: RunID) async {
        guard let output = hostServices.terminalOutput else {
            return
        }
        let linked = Set(knownToolCalls.values.filter { !$0.finished }.flatMap(\.terminalIDs)).intersection(activeTerminalIDs)
        for id in linked {
            guard !Task.isCancelled, currentRunID == run, isRunning else {
                return
            }
            guard terminalOutputs[id]?.exitCode == nil, terminalOutputs[id]?.signal == nil else { continue }
            if let snapshot = try? await output(id), !Task.isCancelled, currentRunID == run, isRunning {
                rememberTerminalOutput(snapshot, id: id)
            }
        }
    }

    /// Runs while a child has a terminal that has not exited, so its output keeps coming between turns.
    private func monitorChildTerminals() {
        guard childContinuation != nil, childTerminalMonitor == nil, hostServices.terminalOutput != nil else {
            return
        }
        childTerminalMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard await self?.refreshChildTerminals() == true else { break }
            }
            await self?.childTerminalsFinished()
        }
    }

    private func refreshChildTerminals() async -> Bool {
        guard let read = hostServices.terminalOutput else {
            return false
        }
        let running = activeTerminalIDs.filter { terminalID in
            (terminalOwners[terminalID]) != nil
                && terminalOutputs[terminalID]?.exitCode == nil && terminalOutputs[terminalID]?.signal == nil
        }
        for id in running {
            if let snapshot = try? await read(id) { rememberTerminalOutput(snapshot, id: id) }
        }
        return !running.isEmpty
    }

    private func childTerminalsFinished() { childTerminalMonitor = nil }

    private func refreshFinishingTerminals(_ key: CallKey, status: ACPToolCallStatus?) async {
        guard status == .completed || status == .failed, let output = hostServices.terminalOutput,
              let ids = knownToolCalls[key]?.terminalIDs else { return }
        for id in ids where activeTerminalIDs.contains(id) && terminalOutputs[id]?.exitCode == nil && terminalOutputs[id]?.signal == nil {
            if let snapshot = try? await output(id) { rememberTerminalOutput(snapshot, id: id) }
        }
    }

    private func rememberTerminalOutput(_ output: ACPTerminalOutput, id: String) {
        guard activeTerminalIDs.contains(id) else {
            return
        }
        var retained = output
        retained.output = String(output.output.suffix(200_000))
        retained.truncated = output.truncated || retained.output != output.output
        let previous = terminalOutputs[id]
        guard previous != retained, !(previous?.exitCode != nil && retained.exitCode == nil),
              !(previous?.signal != nil && retained.signal == nil) else { return }
        terminalOutputs[id] = retained
        for (key, call) in knownToolCalls where !call.finished && call.terminalIDs.contains(id) {
            sink(for: key.owner)?.yield(Self.wrapped(
                .toolCallOutputSnapshot(id: key.id, text: terminalText(call.terminalIDs)), owner: key.owner))
        }
    }

    /// The methods that act for a session, so the session they name has to be one of this chat's.
    private static let sessionMethods: Set<String> = [
        "session/request_permission", "elicitation/create", "fs/read_text_file", "fs/write_text_file",
        "terminal/create", "terminal/output", "terminal/wait_for_exit", "terminal/kill", "terminal/release"
    ]

    private func dispatchRequest(method: String, params: JSONValue?, historical: Bool = false) async -> Result<JSONValue, JSONRPCError> {
        var owner: String?
        if historical || starting?.isReplaying == true {
            switch method {
            case "session/request_permission":
                return .success(.object(["outcome": ACPRequestPermissionOutcome.cancelled.jsonValue]))
            case "elicitation/create":
                return .success(.object(["action": "cancel"]))
            case "fs/read_text_file":
                break
            default:
                return .failure(.invalidParams("Cannot perform actions during session replay."))
            }
        }
        if Self.sessionMethods.contains(method) {
            switch origin(of: params?.string("sessionId")) {
            case .root:
                break
            case .child(let id):
                owner = id
            case .foreign(let id):
                return .failure(.invalidParams("Unknown session “\(id)”."))
            }
            // A terminal answers only the session that created it.
            if method.hasPrefix("terminal/"), params?.string("sessionId") != nil,
               let terminalId = params?.string("terminalId"), let creator = terminalOwners[terminalId],
               creator != owner {
                return .failure(.invalidParams("That terminal belongs to another session."))
            }
        }
        switch method {
        case "session/request_permission":
            return await handlePermissionRequest(params: params, owner: owner)
        case "elicitation/create":
            guard let askText = hostServices.askText else {
                return .failure(.methodNotFound(method))
            }
            guard let params else {
                return .failure(.invalidParams("Missing params."))
            }
            let prompt = ACPElicitationPrompt(
                sessionId: params.string("sessionId"), toolCallId: params.string("toolCallId"),
                title: params.string("title") ?? params["requestedSchema"]?.string("title") ?? "Input needed",
                message: params.string("message") ?? "")
            if stopRequested {
                return .success(.object(["action": "cancel"]))
            }
            if let answer = await askText(prompt) {
                return .success(ACPElicitationOutcome.acceptResponse(text: answer))
            }
            return .success(.object(["action": "decline"]))
        case "fs/read_text_file":
            guard let service = hostServices.readTextFile else {
                return .failure(.methodNotFound(method))
            }
            guard let params else {
                return .failure(.invalidParams("Missing params."))
            }
            do {
                let request = try ACPReadTextFileRequest(jsonValue: params)
                let text = try await service(request)
                return .success(.object(["content": .string(request.windowed(text))]))
            } catch let error as JSONRPCError { return .failure(error) } catch { return .failure(.internalError(error.localizedDescription)) }
        case "fs/write_text_file":
            guard let service = hostServices.writeTextFile else {
                return .failure(.methodNotFound(method))
            }
            guard permissionMode != .plan else {
                return .failure(JSONRPCError(code: -32_000, message: "Writes are not allowed in plan mode."))
            }
            guard let params else {
                return .failure(.invalidParams("Missing params."))
            }
            do {
                let write = try ACPWriteTextFileRequest(jsonValue: params)
                var checkpointRun: RunID?
                var checkpointPath: String?
                if let checkpoints, let runID = currentRunID {
                    let relative = write.path.hasPrefix(cwd + "/") ? String(write.path.dropFirst(cwd.count + 1)) : write.path
                    let original: String?
                    if let read = hostServices.readTextFile {
                        original = try? await read(ACPReadTextFileRequest(sessionId: write.sessionId, path: write.path))
                    } else { original = nil }
                    await checkpoints.willChange(run: runID, path: relative, original: original)
                    checkpointRun = runID
                    checkpointPath = relative
                }
                try await service(write)
                if let writer = owner ?? rootSessionID { fileEffectOwners[write.path, default: []].insert(writer) }
                recordFiles([write.path], child: owner)
                if let checkpoints, let checkpointRun, let checkpointPath {
                    await checkpoints.didChange(run: checkpointRun, path: checkpointPath, written: write.content)
                }
                return .success(.object([:]))
            } catch let error as JSONRPCError { return .failure(error) } catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/create":
            guard let service = hostServices.createTerminal else {
                return .failure(.methodNotFound(method))
            }
            guard permissionMode != .plan else {
                return .failure(JSONRPCError(code: -32_000, message: "Terminals are not allowed in plan mode."))
            }
            guard let params else {
                return .failure(.invalidParams("Missing params."))
            }
            do {
                let request = try ACPCreateTerminalRequest(jsonValue: params)
                let terminalId = try await service(request)
                if stopRequested || connection == nil {
                    try? await hostServices.releaseTerminal?(terminalId)
                    return .failure(.internalError("The run stopped before the terminal was created."))
                }
                activeTerminalIDs.insert(terminalId)
                terminalOwners.updateValue(owner, forKey: terminalId)
                terminalCommands[terminalId] = request.commandLine
                terminalDirectories[terminalId] = request.cwd ?? cwd
                if owner != nil { monitorChildTerminals() }
                return .success(.object(["terminalId": .string(terminalId)]))
            } catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/output":
            guard let service = hostServices.terminalOutput else {
                return .failure(.methodNotFound(method))
            }
            guard let terminalId = params?.string("terminalId") else {
                return .failure(.invalidParams("Missing terminalId."))
            }
            do {
                let output = try await service(terminalId)
                rememberTerminalOutput(output, id: terminalId)
                return .success(output.jsonValue)
            } catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/wait_for_exit":
            guard let service = hostServices.waitForTerminalExit else {
                return .failure(.methodNotFound(method))
            }
            guard let terminalId = params?.string("terminalId") else {
                return .failure(.invalidParams("Missing terminalId."))
            }
            do {
                let output = try await service(terminalId)
                rememberTerminalOutput(output, id: terminalId)
                return .success(output.jsonValue)
            } catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/kill":
            guard let service = hostServices.killTerminal else {
                return .failure(.methodNotFound(method))
            }
            guard let terminalId = params?.string("terminalId") else {
                return .failure(.invalidParams("Missing terminalId."))
            }
            do { try await service(terminalId); return .success(.object([:])) } catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/release":
            guard let service = hostServices.releaseTerminal else {
                return .failure(.methodNotFound(method))
            }
            guard let terminalId = params?.string("terminalId") else {
                return .failure(.invalidParams("Missing terminalId."))
            }
            do {
                if activeTerminalIDs.contains(terminalId), let output = try? await hostServices.terminalOutput?(terminalId) {
                    rememberTerminalOutput(output, id: terminalId)
                }
                try await service(terminalId)
                activeTerminalIDs.remove(terminalId)
                return .success(.object([:]))
            } catch { return .failure(.internalError(error.localizedDescription)) }
        default:
            guard let handler = extensions.first(where: { $0.handles(method: method) }) else {
                return .failure(.methodNotFound(method))
            }
            if let other = params?.string("sessionId"), let sessionId, other != sessionId {
                return .failure(.invalidParams("Unknown session “\(other)”."))
            }
            return await handler.handleRequest(method: method, params: params, session: self)
        }
    }

    private func handlePermissionRequest(params: JSONValue?, owner: String?) async -> Result<JSONValue, JSONRPCError> {
        guard let params else {
            return .failure(.invalidParams("Missing params."))
        }
        let request: ACPRequestPermission
        do { request = try ACPRequestPermission(jsonValue: params) } catch { return .failure(.invalidParams(error.localizedDescription)) }

        // Umbra's PermissionMode governs locally: in Plan mode, reject without a card.
        if permissionMode == .plan {
            if let reject = request.options.first(where: { $0.kind == .rejectOnce }) ?? request.options.first(where: { $0.kind.isReject }) {
                return .success(.object(["outcome": ACPRequestPermissionOutcome.selected(optionId: reject.optionId).jsonValue]))
            }
            return .success(.object(["outcome": ACPRequestPermissionOutcome.cancelled.jsonValue]))
        }

        // With no run on screen nobody could see a child's card.
        if owner != nil, sink(for: owner) == nil {
            return .success(.object(["outcome": ACPRequestPermissionOutcome.cancelled.jsonValue]))
        }

        let callID = request.toolCall.toolCallId
        let key = CallKey(owner: owner, id: callID)
        let name = request.toolCall.displayName ?? "tool"
        _ = updateToolCall(key, patch: ToolCallPatch(
            name: request.toolCall.displayName, kind: request.toolCall.kind,
            input: request.toolCall.rawInput, output: nil, content: request.toolCall.content ?? []))
        let commandText: String = {
            if let raw = request.toolCall.rawInput {
                if let command = raw.string("command") {
                    return command
                }
                return (try? raw.serialized()) ?? name
            }
            return request.toolCall.title ?? name
        }()
        var suggested: PermissionRule?
        if let raw = request.toolCall.rawInput {
            if let command = raw.string("command") {
                suggested = PermissionRule.suggestion(forCommand: command)
            } else if let path = raw.string("path") {
                suggested = PermissionRule(tool: "Edit", pattern: path)
            }
        }
        let approval = ApprovalRequest(
            title: request.toolCall.title ?? name,
            command: commandText,
            suggestedRule: suggested?.description,
            callID: callID,
            toolName: name)
        pendingOptions[key] = request.options
        if let suggested { pendingSuggestedRules[key] = suggested }
        sink(for: owner)?.yield(Self.wrapped(.stateChanged(.awaitingApproval(callID: callID)), owner: owner))
        sink(for: owner)?.yield(Self.wrapped(.approvalRequested(approval), owner: owner))
        let outcome: ACPRequestPermissionOutcome = await withCheckedContinuation { continuation in
            pendingApprovals[key] = continuation
            if stopRequested, owner == nil {
                resumeApproval(key, outcome: .cancelled)
                return
            }
            guard permissionTimeout > .zero else {
                return
            }
            permissionTimeouts[key] = Task {
                try? await Task.sleep(for: permissionTimeout)
                guard !Task.isCancelled else {
                    return
                }
                // Marked before the agent hears `cancelled`, so its reply is read as a timeout.
                self.timedOutCalls.insert(key)
                guard self.resumeApproval(key, outcome: .cancelled) else {
                    self.timedOutCalls.remove(key)
                    return
                }
                self.sink(for: owner)?.yield(Self.wrapped(.toolCallFinished(
                    id: callID, name: name,
                    output: ToolOutput(Self.permissionTimedOutNote, isError: true)), owner: owner))
            }
        }
        return .success(.object(["outcome": outcome.jsonValue]))
    }
}
