import Foundation

/// Owns one ACP connection over an injected `ACPTransport`: frame parsing, pending-request
/// correlation, notification dispatch, and cancellation.
///
/// Handlers are installed with `setRequestHandler` / `setNotificationHandler` after creation so
/// an owner (client session, fake agent, future agent endpoint) can wire itself without a
/// construction cycle.
public actor ACPConnection {
    /// A line longer than this is a protocol failure, not a message (10 MiB).
    public static let maxLineBytes = 10 * 1_024 * 1_024

    public typealias RequestHandler = @Sendable (_ method: String, _ params: JSONValue?) async -> Result<JSONValue, JSONRPCError>
    /// What to tell the peer about a request given up on; the second argument says why when it was
    /// not the caller's own cancellation.
    public typealias Cancellation = @Sendable (JSONRPCID, String?) -> JSONRPCMessage
    public typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue?) async -> Void
    public typealias CloseHandler = @Sendable (_ error: ACPError?) async -> Void

    private let transport: any ACPTransport
    private var nextID = 1
    private var pending: [JSONRPCID: CheckedContinuation<JSONValue, Error>] = [:]
    private var unsent: Set<JSONRPCID> = []
    /// The writes still going, by request. Over HTTP a write lasts until the whole reply has arrived.
    private var sendTasks: [JSONRPCID: Task<Void, Never>] = [:]
    private var cancellations: [JSONRPCID: Cancellation] = [:]
    private var timeoutTasks: [JSONRPCID: Task<Void, Never>] = [:]
    private var responseHooks: [JSONRPCID: @Sendable (JSONValue) -> Void] = [:]
    private var readerTask: Task<Void, Never>?
    private var closed = false
    private var closeError: ACPError?

    private var requestHandler: RequestHandler?
    // Pick the handler on the reader, before a concurrent task can cross the load response.
    private var replayHandlers: [JSONRPCID: RequestHandler] = [:]
    private var notificationHandler: NotificationHandler?
    private var closeHandler: CloseHandler?

    public init(transport: any ACPTransport) {
        self.transport = transport
    }

    public var isClosed: Bool { closed }

    public func setRequestHandler(_ handler: RequestHandler?) { requestHandler = handler }
    public func setNotificationHandler(_ handler: NotificationHandler?) { notificationHandler = handler }
    public func setCloseHandler(_ handler: CloseHandler?) { closeHandler = handler }

    public func start() {
        guard readerTask == nil else {
            return
        }
        readerTask = Task { [weak self] in
            guard let self else {
                return
            }
            await self.readLoop()
        }
    }

    // MARK: - Sending

    /// `onResult` runs on the reader, before any later frame is handled: an owner that must tell what
    /// came before the response from what came after records the boundary there.
    public func request(
        method: String, params: JSONValue? = nil, timeout: Duration? = nil,
        replayHandler: RequestHandler? = nil,
        cancellation: Cancellation? = nil,
        onResult: (@Sendable (JSONValue) -> Void)? = nil
    ) async throws -> JSONValue {
        guard !closed else { throw ACPError.transportClosed }
        let id = JSONRPCID.int(nextID)
        nextID += 1
        let message = JSONRPCMessage.request(id: id, method: method, params: params)
        let data = try message.serialized()
        if cancellation != nil { try Task.checkCancellation() }
        if let onResult { responseHooks[id] = onResult }
        if let replayHandler { replayHandlers[id] = replayHandler }
        if let cancellation { cancellations[id] = cancellation }
        return try await withTaskCancellationHandler {
            try await sendRequest(id, data: data, timeout: timeout, method: method)
        } onCancel: {
            guard cancellation != nil else {
                return
            }
            Task { await self.cancelPending(id) }
        }
    }

    // Cancellation is opt-in. ACP sessions manage their own turn-level cancellation.
    private func cancelPending(_ id: JSONRPCID) async {
        let cancellation = cancellations[id], sending = sendTasks[id]
        guard let continuation = takePending(id) else {
            return
        }
        continuation.resume(throwing: CancellationError())
        await abandon(id, cancellation: cancellation, sending: sending, reason: nil)
    }

    /// Tells the peer, then stops waiting on the write: over HTTP it is also the wait for the reply.
    private func abandon(_ id: JSONRPCID, cancellation: Cancellation?, sending: Task<Void, Never>?, reason: String?) async {
        if let cancellation, !unsent.contains(id) {
            try? await transport.send(try cancellation(id, reason).serialized())
        }
        sending?.cancel()
    }

    private func sendRequest(_ id: JSONRPCID, data: Data, timeout: Duration?, method: String) async throws -> JSONValue {
        let transport = self.transport
        // A cancellable request is timed from the start, so a write that lasts as long as the reply
        // (HTTP) cannot outlive it. The others are timed once the request has been written.
        let timedFromStart = cancellations[id] != nil
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            unsent.insert(id)
            if timedFromStart, let timeout { arm(timeout, id: id, method: method) }
            let sending = Task {
                self.unsent.remove(id)
                guard self.pending[id] != nil else {
                    return
                }
                do {
                    try await transport.send(data)
                } catch let error as ACPError {
                    self.takePending(id)?.resume(throwing: error)
                    return
                } catch {
                    self.takePending(id)?.resume(throwing: ACPError.transportClosed)
                    return
                }
                self.sendTasks[id] = nil
                if !timedFromStart, let timeout, self.pending[id] != nil { self.arm(timeout, id: id, method: method) }
            }
            sendTasks[id] = sending
        }
    }

    private func arm(_ timeout: Duration, id: JSONRPCID, method: String) {
        timeoutTasks[id] = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else {
                return
            }
            await self.expire(id: id, method: method)
        }
    }

    private func expire(id: JSONRPCID, method: String) async {
        let cancellation = cancellations[id], sending = sendTasks[id]
        guard let continuation = takePending(id) else {
            return
        }
        continuation.resume(throwing: ACPError.timeout(method))
        guard cancellation != nil else {
            return
        }
        await abandon(id, cancellation: cancellation, sending: sending, reason: "The request timed out.")
    }

    private func takePending(_ id: JSONRPCID) -> CheckedContinuation<JSONValue, Error>? {
        timeoutTasks.removeValue(forKey: id)?.cancel()
        responseHooks[id] = nil
        replayHandlers[id] = nil
        cancellations[id] = nil
        sendTasks[id] = nil
        return pending.removeValue(forKey: id)
    }

    public func notify(method: String, params: JSONValue? = nil) async throws {
        guard !closed else { throw ACPError.transportClosed }
        try await transport.send(try JSONRPCMessage.notification(method: method, params: params).serialized())
    }

    public func respond(id: JSONRPCID, result: JSONValue) async {
        try? await transport.send(try JSONRPCMessage.result(id: id, result: result).serialized())
    }

    public func respondError(id: JSONRPCID, error: JSONRPCError) async {
        try? await transport.send(try JSONRPCMessage.error(id: id, error: error).serialized())
    }

    public func close() async {
        guard !closed else {
            return
        }
        closed = true
        readerTask?.cancel()
        for task in timeoutTasks.values { task.cancel() }
        timeoutTasks.removeAll()
        // A frame that already failed the connection keeps its reason. A normal close does not.
        failAllPending(with: closeError ?? ACPError.transportClosed)
        await transport.close()
    }

    // MARK: - Receiving

    private func readLoop() async {
        var buffer = Data()
        var failure: ACPError?
        outer: for await chunk in transport.incoming {
            if Task.isCancelled { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                if line.count > Self.maxLineBytes {
                    failure = .malformedFrame("line exceeds \(Self.maxLineBytes) bytes")
                    break outer
                }
                let trimmed = line.filter { $0 != UInt8(ascii: "\r") }
                if trimmed.isEmpty { continue }
                await handle(frame: Data(trimmed))
            }
            if buffer.count > Self.maxLineBytes {
                failure = .malformedFrame("line exceeds \(Self.maxLineBytes) bytes")
                break
            }
        }
        let error = failure ?? closeError
        guard !closed else {
            return
        }
        closed = true
        failAllPending(with: error ?? ACPError.transportClosed)
        if let closeHandler { await closeHandler(error) }
    }

    private func failAllPending(with error: Error) {
        let waiters = pending
        pending = [:]
        replayHandlers = [:]
        responseHooks = [:]
        for task in timeoutTasks.values { task.cancel() }
        timeoutTasks = [:]
        for task in sendTasks.values { task.cancel() }
        sendTasks = [:]
        cancellations = [:]
        for (_, continuation) in waiters { continuation.resume(throwing: error) }
    }

    private func handle(frame: Data) async {
        let message: JSONRPCMessage
        do {
            message = try JSONRPCMessage(parsing: frame)
        } catch let error as ACPError {
            // A malformed frame must not corrupt the connection silently: surface it as closure.
            closeError = error
            await close()
            if let closeHandler { await closeHandler(error) }
            return
        } catch {
            closeError = .malformedFrame(error.localizedDescription)
            await close()
            if let closeHandler, let closeError { await closeHandler(closeError) }
            return
        }
        switch message {
        case let .result(id, result):
            responseHooks.removeValue(forKey: id)?(result)
            takePending(id)?.resume(returning: result)
        case let .error(id, error):
            if let id, let continuation = takePending(id) {
                continuation.resume(throwing: ACPError.agentError(error))
            }
        case let .notification(method, params):
            if let notificationHandler { await notificationHandler(method, params) }
        case let .request(id, method, params):
            guard let requestHandler = replayHandlers.values.first ?? requestHandler else {
                await respondError(id: id, error: .methodNotFound(method))
                return
            }
            // Requests run concurrently with the reader: a handler may itself call back
            // (permission, fs, terminal) and must not block response correlation.
            Task {
                switch await requestHandler(method, params) {
                case .success(let result):
                    await self.respond(id: id, result: result)
                case .failure(let error):
                    await self.respondError(id: id, error: error)
                }
            }
        }
    }
}
