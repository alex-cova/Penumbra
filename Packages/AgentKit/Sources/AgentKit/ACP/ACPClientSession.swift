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
    public nonisolated let checkpoints: CheckpointLog?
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
    }

    public struct ReportedFileEdit: Sendable, Equatable {
        public let path: String
        public let original: String?
        public let written: String

        public init(path: String, original: String?, written: String) {
            self.path = path
            self.original = original
            self.written = written
        }
    }

    public private(set) var reportedFileEdits: [String: ReportedFileEdit] = [:]

    private var knownToolCalls: [String: ToolCallState] = [:]
    private var terminalCommands: [String: String] = [:]
    private var terminalDirectories: [String: String] = [:]
    private var terminalOutputs: [String: ACPTerminalOutput] = [:]
    private var activeTerminalIDs: Set<String> = []

    private var pendingApprovals: [String: CheckedContinuation<ACPRequestPermissionOutcome, Never>] = [:]
    private var permissionTimeouts: [String: Task<Void, Never>] = [:]
    /// Calls whose permission card timed out in this run.
    private var timedOutCalls: Set<String> = []
    private var pendingOptions: [String: [ACPPermissionOption]] = [:]
    private var pendingSuggestedRules: [String: PermissionRule] = [:]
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
        extensions: [any ACPClientExtension] = []
    ) {
        self.authenticationPolicy = authenticationPolicy
        self.extensions = extensions
        self.checkpoints = checkpoints
        self.transport = transport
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

    @discardableResult
    public func connect() async throws -> ACPInitializeResponse {
        if let initializeResponse { return initializeResponse }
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
        let request = ACPInitializeRequest(
            clientCapabilities: hostServices.clientCapabilities, clientInfo: clientInfo)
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
        if let sessionId { return sessionId }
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
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        do {
            return try await startSession(method: "session/load", extra: ["sessionId": .string(id)], connection: connection)
        } catch {
            try await authenticateIfAgentDemandsIt(error, connection: connection)
            return try await startSession(method: "session/load", extra: ["sessionId": .string(id)], connection: connection)
        }
    }

    /// `-32000` means "authenticate first" only when the agent advertised a method.
    /// A stale session id, with no method advertised, is returned unchanged.
    private func authenticateIfAgentDemandsIt(_ error: Error, connection: ACPConnection) async throws {
        guard authenticationPolicy == .automatic, case ACPError.agentError(let rpc) = error, rpc.code == -32000,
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
            "mcpServers": .array(mcpServers),
        ]
        if !additionalDirectories.isEmpty {
            params["additionalDirectories"] = .array(additionalDirectories.map(JSONValue.string))
        }
        for (key, value) in extra { params[key] = value }
        let raw = try await connection.request(method: method, params: .object(params), timeout: requestTimeout)
        let fallback = method == "session/load" ? extra["sessionId"]?.stringValue : nil
        let response = try ACPNewSessionResponse(jsonValue: raw, fallbackSessionID: fallback)
        sessionId = response.sessionId
        if let modes = response.modes { modeState = modes }
        if let models = response.models { modelState = models }
        if !response.configOptions.isEmpty { configOptions = response.configOptions }
        return response.sessionId
    }

    private func authenticate(connection: ACPConnection) async throws {
        guard let method = initializeResponse?.authMethods.first else {
            throw ACPError.agentError(JSONRPCError(code: -32000, message: "Authentication required, but the agent advertised no auth methods."))
        }
        _ = try await connection.request(
            method: "authenticate", params: .object(["methodId": .string(method.id)]), timeout: requestTimeout)
    }

    public func ensureSession() async throws -> String {
        if let sessionId { return sessionId }
        return try await newSession()
    }

    /// Resumes a session without replaying history (unlike `loadSession`).
    @discardableResult
    public func resumeSession(id: String) async throws -> String {
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        let raw = try await connection.request(
            method: "session/resume",
            params: .object(["sessionId": .string(id), "cwd": .string(cwd)]),
            timeout: requestTimeout)
        let response = try ACPNewSessionResponse(jsonValue: raw)
        sessionId = response.sessionId
        if let modes = response.modes { modeState = modes }
        if let models = response.models { modelState = models }
        if !response.configOptions.isEmpty { configOptions = response.configOptions }
        return response.sessionId
    }

    public func listSessions(cwd: String? = nil) async throws -> JSONValue {
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        var params: [String: JSONValue] = [:]
        if let cwd { params["cwd"] = .string(cwd) }
        return try await connection.request(method: "session/list", params: .object(params), timeout: requestTimeout)
    }

    public func deleteSession(id: String) async throws {
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        _ = try await connection.request(
            method: "session/delete", params: .object(["sessionId": .string(id)]), timeout: requestTimeout)
        if sessionId == id { sessionId = nil }
    }

    public func closeSession(id: String) async throws {
        _ = try await connect()
        guard let connection else { throw ACPError.notConnected }
        _ = try await connection.request(
            method: "session/close", params: .object(["sessionId": .string(id)]), timeout: requestTimeout)
        if sessionId == id { sessionId = nil }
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
        guard configOptionsRevision == revision else { return configOptions }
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
        knownToolCalls = [:]
        reportedFileEdits = [:]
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
                guard let self else { return }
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
                "prompt": .array(blocks.map(\.jsonValue)),
            ])
            let raw = try await connection.request(method: "session/prompt", params: params)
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
            if case .agentError(let rpc) = error {
                finishRun(.failed(rpc.message), continuation: continuation)
            } else if error == .transportClosed {
                finishRun(.failed("The ACP agent disconnected."), continuation: continuation)
            } else {
                finishRun(.failed(error.localizedDescription), continuation: continuation)
            }
        } catch {
            finishRun(.failed(error.localizedDescription), continuation: continuation)
        }
    }

    private func finishRun(_ ending: RunEnding, continuation: AsyncStream<AgentEvent>.Continuation) {
        guard !runEndedSent else { return }
        runEndedSent = true
        isRunning = false
        activeRunTask = nil
        if activeContinuation != nil { activeContinuation = nil }
        continuation.yield(.stateChanged(.idle))
        continuation.yield(.runEnded(ending))
        continuation.finish()
    }

    /// Sends `session/cancel`, answers pending permissions as cancelled, and (via the agent's
    /// `cancelled` prompt response) ends the run with `.stopped`.
    public func stop() async {
        stopRequested = true
        let approvals = pendingApprovals
        pendingApprovals = [:]
        for task in permissionTimeouts.values { task.cancel() }
        permissionTimeouts = [:]
        pendingOptions = [:]
        pendingSuggestedRules = [:]
        finishUnansweredCalls(approvals.keys)
        for (_, continuation) in approvals { continuation.resume(returning: .cancelled) }
        cancelInteractions()
        if let kill = hostServices.killTerminal {
            for id in activeTerminalIDs { try? await kill(id) }
        }
        guard let connection, let sessionId else { return }
        try? await connection.notify(method: "session/cancel", params: .object(["sessionId": .string(sessionId)]))
    }

    public var stoppableTerminalCalls: Set<String> {
        guard hostServices.killTerminal != nil else { return [] }
        return Set(knownToolCalls.compactMap { id, call in
            !call.finished && call.terminalIDs.contains { activeTerminalIDs.contains($0) && terminalOutputs[$0]?.exitCode == nil
                && terminalOutputs[$0]?.signal == nil } ? id : nil
        })
    }

    public func stopTerminals(for callID: String) async {
        guard stoppableTerminalCalls.contains(callID), let kill = hostServices.killTerminal,
              let terminals = knownToolCalls[callID]?.terminalIDs else { return }
        for id in terminals where activeTerminalIDs.contains(id) { try? await kill(id) }
    }

    /// Hard stop: closes the transport. The run ends with `.failed` via the close handler.
    public func close() async {
        await stop()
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
        guard let options = pendingOptions[callID] else { return }
        let outcome: ACPRequestPermissionOutcome
        switch decision {
        case .approve, .approveEditing:
            if let option = options.first(where: { $0.kind == .allowOnce }) ?? options.first(where: { $0.kind.isAllow }) ?? options.first {
                outcome = .selected(optionId: option.optionId)
                recordAllowAlwaysIfNeeded(callID: callID, option: option)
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
        resumeApproval(callID: callID, outcome: outcome)
    }

    /// Selects a specific permission option by id (e.g. an "allow always" button).
    public func resolvePermission(callID: String, optionId: String) {
        guard let options = pendingOptions[callID], let option = options.first(where: { $0.optionId == optionId }) else { return }
        recordAllowAlwaysIfNeeded(callID: callID, option: option)
        resumeApproval(callID: callID, outcome: .selected(optionId: optionId))
    }

    private func recordAllowAlwaysIfNeeded(callID: String, option: ACPPermissionOption) {
        guard option.kind == .allowAlways, let rule = pendingSuggestedRules[callID] else { return }
        permissionRules.add(rule, to: .allow)
    }

    @discardableResult
    private func resumeApproval(callID: String, outcome: ACPRequestPermissionOutcome) -> Bool {
        permissionTimeouts.removeValue(forKey: callID)?.cancel()
        guard let continuation = pendingApprovals.removeValue(forKey: callID) else { return false }
        pendingOptions.removeValue(forKey: callID)
        pendingSuggestedRules.removeValue(forKey: callID)
        activeContinuation?.yield(.stateChanged(.streaming))
        continuation.resume(returning: outcome)
        return true
    }

    public var awaitingApproval: [String] { Array(pendingApprovals.keys) }

    static let permissionTimedOutNote = "Permission request timed out. The tool was not run."
    static let permissionCancelledNote = "Cancelled before it was answered. The tool was not run."
    static let unansweredPermissionEnding = "A permission request was not answered in time, so the agent ended its turn. Nothing was run."

    /// Finishes the tool call of each card nobody will answer now (Stop, a disconnect), so the
    /// host clears it and the transcript says why. Some agents send their own update afterwards;
    /// others never do, and the card would stay with live buttons.
    private func finishUnansweredCalls(_ callIDs: some Sequence<String>) {
        guard let continuation = activeContinuation else { return }
        for callID in callIDs {
            continuation.yield(.toolCallFinished(
                id: callID, name: knownToolCalls[callID]?.name ?? "tool",
                output: ToolOutput(Self.permissionCancelledNote, isError: true)))
        }
    }

    /// What a finished tool call shows. A call whose permission timed out keeps saying so when the
    /// agent reports the call afterwards, instead of the agent's own text replacing the reason.
    private func finishedOutput(id: String, text: String, isError: Bool) -> ToolOutput {
        guard timedOutCalls.contains(id) else { return ToolOutput(text, isError: isError) }
        return ToolOutput(Self.permissionTimedOutNote + (text.isEmpty ? "" : "\n" + text), isError: true)
    }

    /// Answers a question an extension asked (`askQuestion`); `nil` skips it. A late or unknown
    /// answer is ignored, matching `AgentSession.answerQuestion`.
    public func answerQuestion(callID: String, answer: String?) {
        interactionTimeouts.removeValue(forKey: callID)?.cancel()
        guard let continuation = pendingQuestions.removeValue(forKey: callID) else { return }
        activeContinuation?.yield(.stateChanged(.streaming))
        continuation.resume(returning: answer.map(ACPQuestionOutcome.answered) ?? .skipped)
    }

    /// Answers a plan an extension proposed (`proposePlan`). A late or unknown decision is ignored.
    public func resolvePlan(callID: String, decision: PlanDecision) {
        interactionTimeouts.removeValue(forKey: callID)?.cancel()
        guard let continuation = pendingPlans.removeValue(forKey: callID) else { return }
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
        guard knownToolCalls[id] == nil else { return }
        knownToolCalls[id] = ToolCallState(name: name)
        activeContinuation?.yield(.toolCallStarted(id: id, name: name))
        if let arguments, let text = try? arguments.serialized() {
            activeContinuation?.yield(.toolCallArguments(id: id, name: name, arguments: text))
        }
    }

    /// Finishes a tool row an extension started.
    public func finishToolCall(id: String, output: String, isError: Bool = false) {
        activeContinuation?.yield(.toolCallFinished(
            id: id, name: knownToolCalls[id]?.name ?? "tool", output: ToolOutput(output, isError: isError)))
    }

    /// Shows a question card on the call's row and waits for `answerQuestion`. Always returns: Stop,
    /// a disconnect and `permissionTimeout` answer `.cancelled`, and with no run on screen (nobody
    /// could see the card) it is `.cancelled` at once.
    public func askQuestion(callID: String, title: String, question: String, options: [String]) async -> ACPQuestionOutcome {
        guard activeContinuation != nil, !stopRequested, pendingQuestions[callID] == nil else { return .cancelled }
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
        guard activeContinuation != nil, !stopRequested, pendingPlans[callID] == nil else { return nil }
        emitToolCall(id: callID, name: title)
        activeContinuation?.yield(.stateChanged(.awaitingPlanApproval(callID: callID)))
        activeContinuation?.yield(.planProposed(callID: callID, plan: plan))
        return await withCheckedContinuation { continuation in
            pendingPlans[callID] = continuation
            armInteractionTimeout(callID: callID)
        }
    }

    private func armInteractionTimeout(callID: String) {
        guard permissionTimeout > .zero else { return }
        interactionTimeouts[callID] = Task {
            try? await Task.sleep(for: permissionTimeout)
            guard !Task.isCancelled else { return }
            self.expireInteraction(callID: callID)
        }
    }

    private func expireInteraction(callID: String) {
        interactionTimeouts.removeValue(forKey: callID)
        let question = pendingQuestions.removeValue(forKey: callID)
        let plan = pendingPlans.removeValue(forKey: callID)
        guard question != nil || plan != nil else { return }
        activeContinuation?.yield(.toolCallFinished(
            id: callID, name: knownToolCalls[callID]?.name ?? "tool",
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
        finishUnansweredCalls(Array(questions.keys) + Array(plans.keys))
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
        let approvals = pendingApprovals
        pendingApprovals = [:]
        for task in permissionTimeouts.values { task.cancel() }
        permissionTimeouts = [:]
        pendingOptions = [:]
        pendingSuggestedRules = [:]
        finishUnansweredCalls(approvals.keys)
        for (_, continuation) in approvals { continuation.resume(returning: .cancelled) }
        cancelInteractions()
        await releaseHostTerminals()
        if let continuation = activeContinuation {
            let message = error.map { "The ACP agent disconnected: \($0.localizedDescription)" } ?? "The ACP agent disconnected."
            finishRun(.failed(message), continuation: continuation)
        }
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
            // Another session's extension traffic is not this chat's.
            if let other = params?.string("sessionId"), let sessionId, other != sessionId { return }
            if let handler = extensions.first(where: { $0.handles(method: method) }) {
                await handler.handleNotification(method: method, params: params, session: self)
            }
            return
        }
        guard let params else { return }
        if let updateSession = params.string("sessionId"), let sessionId, updateSession != sessionId { return }
        guard let updateValue = params["update"] else { return }
        let update = ACPSessionUpdate(jsonValue: updateValue)
        await applyUpdate(update)
    }

    private func applyUpdate(_ update: ACPSessionUpdate) async {
        let continuation = activeContinuation
        switch update {
        case .agentMessageChunk(let block):
            if let text = block.textValue, !text.isEmpty { continuation?.yield(.textDelta(text)) }
        case .agentThoughtChunk(let block):
            if let text = block.textValue, !text.isEmpty { continuation?.yield(.reasoningDelta(text)) }
        case .userMessageChunk:
            break
        case .toolCall(let call):
            let name = updateToolCall(
                id: call.toolCallId, name: call.displayName, kind: call.kind,
                input: call.rawInput, output: call.rawOutput, content: call.content)
            await refreshFinishingTerminals(callID: call.toolCallId, status: call.status)
            emitToolContent(id: call.toolCallId, name: name, content: call.content, status: call.status, continuation: continuation)
        case .toolCallUpdate(let update):
            let name = updateToolCall(
                id: update.toolCallId, name: update.displayName, kind: update.kind,
                input: update.rawInput, output: update.rawOutput, content: update.content ?? [])
            await refreshFinishingTerminals(callID: update.toolCallId, status: update.status)
            if let content = update.content {
                emitToolContent(id: update.toolCallId, name: name, content: content, status: update.status, continuation: continuation)
            } else if let status = update.status, status == .completed || status == .failed {
                finishToolState(id: update.toolCallId, status: status)
                let text = update.rawOutput.flatMap { value -> String? in
                    if ACPToolCall.isCommandName(name), let log = value.string("output_for_prompt") ?? value.string("output") { return log }
                    return value.stringValue ?? (try? value.serialized())
                } ?? terminalText(knownToolCalls[update.toolCallId]?.terminalIDs ?? [])
                continuation?.yield(.toolCallFinished(
                    id: update.toolCallId, name: name,
                    output: commandAwareOutput(id: update.toolCallId, text: text, failed: status == .failed)))
            }
        case .plan(let entries):
            continuation?.yield(.todosUpdated(entries.map(\.todoItem)))
        case .usageUpdate(let usage):
            continuation?.yield(.usage(usage.tokenUsage))
        case .currentModeUpdate(let modeId):
            if var state = modeState { state.currentModeId = modeId; modeState = state }
            continuation?.yield(.stateChanged(.streaming))
        case .configOptionUpdate(let options):
            configOptions = options
            configOptionsRevision += 1
            configOptionsObserver?(options)
        case .availableCommands(let commands):
            availableCommands = commands
        case .sessionInfoUpdate, .unknown:
            break
        }
    }

    private func updateToolCall(
        id: String, name: String?, kind: ACPToolKind?, input: JSONValue?, output: JSONValue?, content: [ACPToolCallContent]
    ) -> String {
        let previous = knownToolCalls[id]
        var call = previous ?? ToolCallState(name: name ?? "tool")
        var arguments = input == .null ? nil : input
        let terminalIDs = content.compactMap { item -> String? in
            guard case .terminal(let terminalID) = item, terminalCommands[terminalID] != nil else { return nil }
            return terminalID
        }
        if !terminalIDs.isEmpty { call.terminalIDs = terminalIDs }
        let edits = content.compactMap { item -> ReportedFileEdit? in
            guard case .diff(let path, let original, let written) = item, !path.isEmpty else { return nil }
            return ReportedFileEdit(path: path, original: original, written: written)
        }
        if !edits.isEmpty { call.reportedEdits = edits }
        let terminalCommand = call.terminalIDs.lazy.compactMap { self.terminalCommands[$0] }.first
        call.isCommand = call.isCommand || kind == .execute || ACPToolCall.isCommandName(name ?? call.name) || terminalCommand != nil
        if call.isCommand {
            if let result = Self.commandResult(from: output) {
                call.commandResult = result.text
                call.commandFailed = result.failed
            }
            call.command = terminalCommand ?? Self.commandLine(from: output) ?? Self.commandLine(from: input) ?? call.command
            let directory = output?.string("current_dir") ?? input?.string("cwd") ?? input?.string("workdir")
            let terminalDirectory = call.terminalIDs.first.flatMap { terminalDirectories[$0] }
            call.commandDirectory = terminalDirectory ?? directory.flatMap { $0.isEmpty ? nil : $0 } ?? call.commandDirectory
            if let command = call.command, command != previous?.command || arguments != nil || call.commandDirectory != previous?.commandDirectory {
                call.name = "run_command"
                var object = arguments?.objectValue ?? [:]
                object["command"] = .string(command)
                if let directory = call.commandDirectory { object["cwd"] = .string(directory) }
                arguments = .object(object)
            }
        }
        knownToolCalls[id] = call
        if previous == nil { activeContinuation?.yield(.toolCallStarted(id: id, name: call.name)) }
        if let arguments, let text = try? arguments.serialized() {
            activeContinuation?.yield(.toolCallArguments(id: id, name: call.name, arguments: text))
        }
        if previous?.terminalIDs != call.terminalIDs, !call.terminalIDs.isEmpty {
            let text = terminalText(call.terminalIDs)
            if !text.isEmpty { activeContinuation?.yield(.toolCallOutputSnapshot(id: id, text: text)) }
        }
        return call.name
    }

    private static func commandLine(from value: JSONValue?) -> String? {
        if let argv = value?["command"]?.arrayValue?.compactMap(\.stringValue), let command = argv.first, !command.isEmpty {
            return ACPCreateTerminalRequest.commandLine(command, args: Array(argv.dropFirst()))
        }
        guard let command = value?.string("command"), !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let args = value?["args"]?.arrayValue?.compactMap(\.stringValue), !args.isEmpty {
            return ACPCreateTerminalRequest.commandLine(command, args: args)
        }
        return command
    }

    private func emitToolContent(
        id: String, name: String, content: [ACPToolCallContent],
        status: ACPToolCallStatus?, continuation: AsyncStream<AgentEvent>.Continuation?
    ) {
        guard let continuation else { return }
        let text = content.compactMap { item -> String? in
            if case .terminal(let terminalID) = item, terminalCommands[terminalID] != nil { return nil }
            return item.textValue
        }.joined(separator: "\n")
        switch status {
        case .completed, .failed:
            finishToolState(id: id, status: status)
            let logs = terminalText(knownToolCalls[id]?.terminalIDs ?? [])
            let result = [text, logs].filter { !$0.isEmpty }.joined(separator: "\n")
            continuation.yield(.toolCallFinished(id: id, name: name,
                output: commandAwareOutput(id: id, text: result, failed: status == .failed)))
        case .inProgress:
            if !text.isEmpty { continuation.yield(.toolCallOutput(id: id, chunk: text)) }
        case .pending, nil:
            break
        }
    }

    private static func commandResult(from output: JSONValue?) -> (text: String, failed: Bool)? {
        guard let output else { return nil }
        if output["timed_out"]?.boolValue == true { return ("Timed out", true) }
        if output["cancelled"]?.boolValue == true { return ("Cancelled", true) }
        if let signal = output.int("signal"), signal > 0 { return ("Stopped by signal \(signal)", true) }
        if let code = output.int("exit_code") ?? output.int("exitCode") { return ("Exit code \(code)", code != 0) }
        return nil
    }

    private func commandAwareOutput(id: String, text: String, failed: Bool) -> ToolOutput {
        let call = knownToolCalls[id]
        var result = text
        if let verdict = call?.commandResult, !result.hasSuffix(verdict) {
            result = result.isEmpty ? verdict : result + (result.hasSuffix("\n") ? "" : "\n") + verdict
        }
        return finishedOutput(id: id, text: result, isError: failed || call?.commandFailed == true || terminalFailed(for: id))
    }

    private func terminalFailed(for callID: String) -> Bool {
        knownToolCalls[callID]?.terminalIDs.contains { id in
            guard let output = terminalOutputs[id] else { return false }
            return output.signal != nil || (output.exitCode ?? 0) != 0
        } ?? false
    }

    private func finishToolState(id: String, status: ACPToolCallStatus?) {
        guard let call = knownToolCalls[id], !call.finished else { return }
        knownToolCalls[id]?.finished = true
        guard status == .completed else { return }
        for edit in call.reportedEdits {
            if let previous = reportedFileEdits[edit.path], previous.written == edit.original {
                reportedFileEdits[edit.path] = ReportedFileEdit(path: edit.path, original: previous.original, written: edit.written)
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
        guard let output = hostServices.terminalOutput else { return }
        let linked = Set(knownToolCalls.values.filter { !$0.finished }.flatMap(\.terminalIDs)).intersection(activeTerminalIDs)
        for id in linked {
            guard !Task.isCancelled, currentRunID == run, isRunning else { return }
            guard terminalOutputs[id]?.exitCode == nil, terminalOutputs[id]?.signal == nil else { continue }
            if let snapshot = try? await output(id), !Task.isCancelled, currentRunID == run, isRunning {
                rememberTerminalOutput(snapshot, id: id)
            }
        }
    }

    private func refreshFinishingTerminals(callID: String, status: ACPToolCallStatus?) async {
        guard status == .completed || status == .failed, let output = hostServices.terminalOutput,
              let ids = knownToolCalls[callID]?.terminalIDs else { return }
        for id in ids where activeTerminalIDs.contains(id) && terminalOutputs[id]?.exitCode == nil && terminalOutputs[id]?.signal == nil {
            if let snapshot = try? await output(id) { rememberTerminalOutput(snapshot, id: id) }
        }
    }

    private func rememberTerminalOutput(_ output: ACPTerminalOutput, id: String) {
        guard activeTerminalIDs.contains(id) else { return }
        var retained = output
        retained.output = String(output.output.suffix(200_000))
        retained.truncated = output.truncated || retained.output != output.output
        let previous = terminalOutputs[id]
        guard previous != retained, !(previous?.exitCode != nil && retained.exitCode == nil),
              !(previous?.signal != nil && retained.signal == nil) else { return }
        terminalOutputs[id] = retained
        for (callID, call) in knownToolCalls where !call.finished && call.terminalIDs.contains(id) {
            activeContinuation?.yield(.toolCallOutputSnapshot(id: callID, text: terminalText(call.terminalIDs)))
        }
    }

    private func dispatchRequest(method: String, params: JSONValue?) async -> Result<JSONValue, JSONRPCError> {
        switch method {
        case "session/request_permission":
            return await handlePermissionRequest(params: params)
        case "elicitation/create":
            guard let askText = hostServices.askText else { return .failure(.methodNotFound(method)) }
            guard let params else { return .failure(.invalidParams("Missing params.")) }
            let prompt = ACPElicitationPrompt(
                sessionId: params.string("sessionId"), toolCallId: params.string("toolCallId"),
                title: params.string("title") ?? params["requestedSchema"]?.string("title") ?? "Input needed",
                message: params.string("message") ?? "")
            if stopRequested { return .success(.object(["action": "cancel"])) }
            if let answer = await askText(prompt) {
                return .success(ACPElicitationOutcome.acceptResponse(text: answer))
            }
            return .success(.object(["action": "decline"]))
        case "fs/read_text_file":
            guard let service = hostServices.readTextFile else { return .failure(.methodNotFound(method)) }
            guard let params else { return .failure(.invalidParams("Missing params.")) }
            do {
                let request = try ACPReadTextFileRequest(jsonValue: params)
                let text = try await service(request)
                return .success(.object(["content": .string(request.windowed(text))]))
            } catch let error as JSONRPCError { return .failure(error) }
            catch { return .failure(.internalError(error.localizedDescription)) }
        case "fs/write_text_file":
            guard let service = hostServices.writeTextFile else { return .failure(.methodNotFound(method)) }
            guard permissionMode != .plan else {
                return .failure(JSONRPCError(code: -32000, message: "Writes are not allowed in plan mode."))
            }
            guard let params else { return .failure(.invalidParams("Missing params.")) }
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
                if let checkpoints, let checkpointRun, let checkpointPath {
                    await checkpoints.didChange(run: checkpointRun, path: checkpointPath, written: write.content)
                }
                return .success(.object([:]))
            } catch let error as JSONRPCError { return .failure(error) }
            catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/create":
            guard let service = hostServices.createTerminal else { return .failure(.methodNotFound(method)) }
            guard permissionMode != .plan else {
                return .failure(JSONRPCError(code: -32000, message: "Terminals are not allowed in plan mode."))
            }
            guard let params else { return .failure(.invalidParams("Missing params.")) }
            do {
                let request = try ACPCreateTerminalRequest(jsonValue: params)
                let terminalId = try await service(request)
                if stopRequested || connection == nil {
                    try? await hostServices.releaseTerminal?(terminalId)
                    return .failure(.internalError("The run stopped before the terminal was created."))
                }
                activeTerminalIDs.insert(terminalId)
                terminalCommands[terminalId] = request.commandLine
                terminalDirectories[terminalId] = request.cwd ?? cwd
                return .success(.object(["terminalId": .string(terminalId)]))
            } catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/output":
            guard let service = hostServices.terminalOutput else { return .failure(.methodNotFound(method)) }
            guard let terminalId = params?.string("terminalId") else { return .failure(.invalidParams("Missing terminalId.")) }
            do {
                let output = try await service(terminalId)
                rememberTerminalOutput(output, id: terminalId)
                return .success(output.jsonValue)
            }
            catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/wait_for_exit":
            guard let service = hostServices.waitForTerminalExit else { return .failure(.methodNotFound(method)) }
            guard let terminalId = params?.string("terminalId") else { return .failure(.invalidParams("Missing terminalId.")) }
            do {
                let output = try await service(terminalId)
                rememberTerminalOutput(output, id: terminalId)
                return .success(output.jsonValue)
            }
            catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/kill":
            guard let service = hostServices.killTerminal else { return .failure(.methodNotFound(method)) }
            guard let terminalId = params?.string("terminalId") else { return .failure(.invalidParams("Missing terminalId.")) }
            do { try await service(terminalId); return .success(.object([:])) }
            catch { return .failure(.internalError(error.localizedDescription)) }
        case "terminal/release":
            guard let service = hostServices.releaseTerminal else { return .failure(.methodNotFound(method)) }
            guard let terminalId = params?.string("terminalId") else { return .failure(.invalidParams("Missing terminalId.")) }
            do {
                if activeTerminalIDs.contains(terminalId), let output = try? await hostServices.terminalOutput?(terminalId) {
                    rememberTerminalOutput(output, id: terminalId)
                }
                try await service(terminalId)
                activeTerminalIDs.remove(terminalId)
                return .success(.object([:]))
            }
            catch { return .failure(.internalError(error.localizedDescription)) }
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

    private func handlePermissionRequest(params: JSONValue?) async -> Result<JSONValue, JSONRPCError> {
        guard let params else { return .failure(.invalidParams("Missing params.")) }
        let request: ACPRequestPermission
        do { request = try ACPRequestPermission(jsonValue: params) }
        catch { return .failure(.invalidParams(error.localizedDescription)) }

        // Umbra's PermissionMode governs locally: in Plan mode, reject without a card.
        if permissionMode == .plan {
            if let reject = request.options.first(where: { $0.kind == .rejectOnce }) ?? request.options.first(where: { $0.kind.isReject }) {
                return .success(.object(["outcome": ACPRequestPermissionOutcome.selected(optionId: reject.optionId).jsonValue]))
            }
            return .success(.object(["outcome": ACPRequestPermissionOutcome.cancelled.jsonValue]))
        }

        let callID = request.toolCall.toolCallId
        let name = request.toolCall.displayName ?? "tool"
        _ = updateToolCall(
            id: callID, name: request.toolCall.displayName, kind: request.toolCall.kind,
            input: request.toolCall.rawInput, output: nil, content: request.toolCall.content ?? [])
        let commandText: String = {
            if let raw = request.toolCall.rawInput {
                if let command = raw.string("command") { return command }
                return (try? raw.serialized()) ?? name
            }
            return request.toolCall.title ?? name
        }()
        var suggested: PermissionRule?
        if let raw = request.toolCall.rawInput {
            if let command = raw.string("command") { suggested = PermissionRule.suggestion(forCommand: command) }
            else if let path = raw.string("path") { suggested = PermissionRule(tool: "Edit", pattern: path) }
        }
        let approval = ApprovalRequest(
            title: request.toolCall.title ?? name,
            command: commandText,
            suggestedRule: suggested?.description,
            callID: callID,
            toolName: name)
        pendingOptions[callID] = request.options
        if let suggested { pendingSuggestedRules[callID] = suggested }
        activeContinuation?.yield(.stateChanged(.awaitingApproval(callID: callID)))
        activeContinuation?.yield(.approvalRequested(approval))
        let outcome: ACPRequestPermissionOutcome = await withCheckedContinuation { continuation in
            pendingApprovals[callID] = continuation
            if stopRequested {
                resumeApproval(callID: callID, outcome: .cancelled)
                return
            }
            guard permissionTimeout > .zero else { return }
            permissionTimeouts[callID] = Task {
                try? await Task.sleep(for: permissionTimeout)
                guard !Task.isCancelled else { return }
                // Marked before the agent hears `cancelled`, so its reply is read as a timeout.
                self.timedOutCalls.insert(callID)
                guard self.resumeApproval(callID: callID, outcome: .cancelled) else {
                    self.timedOutCalls.remove(callID)
                    return
                }
                self.activeContinuation?.yield(.toolCallFinished(
                    id: callID, name: name,
                    output: ToolOutput(Self.permissionTimedOutNote, isError: true)))
            }
        }
        return .success(.object(["outcome": outcome.jsonValue]))
    }
}
