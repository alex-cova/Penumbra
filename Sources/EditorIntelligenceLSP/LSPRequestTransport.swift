import Foundation
import JSONRPC
import LanguageServerProtocol

/// Extends the shared framed connection for the requests the pinned protocol dependency cannot
/// cancel (its request continuation ignores task cancellation, so a superseded completion kept
/// running on the server) and the parameterless inlay refresh request it cannot decode.
/// Cancelling the calling task sends `$/cancelRequest` and stops waiting.
///
/// It also answers the requests LanguageClient sends when the server exits or cannot be written to.
/// `JSONRPCSession` (0.9.2) fails a request once when its input ends and again when that request's
/// write then fails, and resuming a continuation twice traps. So its input is never ended and its
/// requests' writes never throw: each one gets a single response, the server's or an error made here.
actor LSPRequestTransport {
    private static let requestPrefix = "umbra-request:"
    private static let prefixBytes = Data(requestPrefix.utf8)
    private static let refreshBytes = Data("inlayHint".utf8)
    private static let capabilitiesBytes = Data("\"capabilities\"".utf8)
    private static let initializeBytes = Data("\"initialize\"".utf8)
    /// A quote inside a JSON string is escaped, so this only matches a key or a whole value.
    private static let idBytes = Data("\"id\"".utf8)
    private let write: DataChannel.WriteHandler
    /// Hands a message to LanguageClient as if the server had sent it.
    private let deliver: @Sendable (Data) -> Void
    private let onRefresh: (@Sendable () -> Void)?
    private var pending: [String: CheckedContinuation<Data, any Error>] = [:]
    /// Ids of the pending requests that count against ``maximumLimitedRequests``.
    private var limitedIDs: Set<String> = []
    /// How many automatic requests (completion, hover, tokens, lenses…) may wait at once. A busy
    /// server piles these up; past the limit a new one fails at once instead of queueing.
    static let maximumLimitedRequests = 64
    private var initializationID: JSONValue?
    /// LanguageClient's requests that have had no response yet.
    private var unanswered: Set<JSONId> = []
    private var isClosed = false
    private(set) var resolvesHints = false

    init(
        write: @escaping DataChannel.WriteHandler,
        deliver: @escaping @Sendable (Data) -> Void = { _ in },
        onRefresh: (@Sendable () -> Void)?
    ) {
        self.write = write
        self.deliver = deliver
        self.onRefresh = onRefresh
    }

    /// A transport over the framed connection, and the channel LanguageClient speaks through it.
    static func connect(
        _ framed: DataChannel, onRefresh: (@Sendable () -> Void)?
    ) -> (transport: LSPRequestTransport, channel: DataChannel) {
        let (messages, continuation) = AsyncStream<Data>.makeStream()
        let transport = LSPRequestTransport(
            write: framed.writeHandler, deliver: { continuation.yield($0) }, onRefresh: onRefresh
        )
        let relay = Task {
            for await message in framed.dataSequence {
                let isHandled = await transport.consume(message)
                if !isHandled { continuation.yield(message) }
            }
            // `messages` stays open: see the note on this type.
            await transport.close()
        }
        continuation.onTermination = { _ in relay.cancel() }
        return (transport, DataChannel(writeHandler: { try await transport.forward($0) }, dataSequence: messages))
    }

    /// Sends a message from LanguageClient. Throws only for a notification or a reply; a request that
    /// cannot be sent is answered with an error instead.
    func forward(_ data: Data) async throws {
        guard let header = Self.header(of: data), header.method != nil, let id = header.id else {
            guard !isClosed else { throw Failure.closed }
            try await write(data)
            return
        }
        unanswered.insert(id)
        guard !isClosed else {
            fail(id, reason: Failure.closed)
            return
        }
        do {
            try await write(advertisingInlayRefresh(in: data))
        } catch {
            fail(id, reason: error)
        }
    }

    private struct Header: Decodable {
        let id: JSONId?
        let method: String?
    }

    private static func header(of data: Data) -> Header? {
        guard has(idBytes, in: data) else {
            return nil
        }
        return try? JSONDecoder().decode(Header.self, from: data)
    }

    private static func has(_ bytes: Data, in data: Data) -> Bool {
        data.range(of: bytes) != nil
    }

    private func fail(_ id: JSONId, reason: any Error) {
        guard unanswered.remove(id) != nil else {
            return
        }
        let error = AnyJSONRPCResponseError(
            code: JSONRPCErrors.internalError, message: "The language server did not answer: \(reason)"
        )
        let response = JSONRPCResponse<JSONValue>(id: id, content: .failure(error))
        if let data = try? JSONEncoder().encode(response) { deliver(data) }
    }

    /// `initialize` with inlay hint refresh support added to its capabilities; other messages as they are.
    private func advertisingInlayRefresh(in data: Data) throws -> Data {
        guard Self.has(Self.initializeBytes, in: data),
              var message = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              message["method"] == .string("initialize"),
              case .hash(var params) = message["params"],
              case .hash(var capabilities) = params["capabilities"] else {
            return data
        }
        initializationID = message["id"]
        var workspace: [String: JSONValue] = [:]
        if case .hash(let existing) = capabilities["workspace"] { workspace = existing }
        workspace["inlayHint"] = .hash(["refreshSupport": .bool(true)])
        capabilities["workspace"] = .hash(workspace)
        params["capabilities"] = .hash(capabilities)
        message["params"] = .hash(params)
        return try JSONEncoder().encode(message)
    }

    /// Returns true for messages handled here and leaves other protocol traffic to LanguageClient.
    func consume(_ data: Data) async -> Bool {
        if !unanswered.isEmpty, let header = Self.header(of: data), header.method == nil, let id = header.id {
            unanswered.remove(id)
        }
        guard Self.has(Self.prefixBytes, in: data)
                || Self.has(Self.refreshBytes, in: data)
                || (initializationID != nil && Self.has(Self.capabilitiesBytes, in: data)),
              let message = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return false }
        if message["method"] == .string("workspace/inlayHint/refresh"), let id = message["id"] {
            if let response = try? JSONEncoder().encode(["jsonrpc": .string("2.0"), "id": id, "result": .null]) {
                try? await write(response)
            }
            onRefresh?()
            return true
        }
        if message["id"] == initializationID, initializationID != nil {
            initializationID = nil
            if case .hash(let result) = message["result"], case .hash(let capabilities) = result["capabilities"],
               case .hash(let options) = capabilities["inlayHintProvider"] {
                resolvesHints = options["resolveProvider"] == .bool(true)
            }
            return false
        }
        guard message["method"] == nil, case .string(let id) = message["id"], id.hasPrefix(Self.requestPrefix) else {
            return false
        }
        if let continuation = pending.removeValue(forKey: id) {
            if let result = message["result"], let encoded = try? JSONEncoder().encode(result) {
                continuation.resume(returning: encoded)
            } else if case .hash(let error) = message["error"] {
                var code = 0
                if case .number(let number) = error["code"] { code = Int(number) }
                var text = ""
                if case .string(let string) = error["message"] { text = string }
                continuation.resume(throwing: LSPServerError(code: code, message: text))
            } else {
                continuation.resume(throwing: Failure.invalidResponse)
            }
        }
        return true
    }

    /// The JSON of the response's `result`. A request still unanswered after `timeout` is
    /// cancelled on the server and throws; a nil `timeout` waits until the server answers or the
    /// calling task is cancelled. A `limited` request counts against ``maximumLimitedRequests``
    /// and throws when that many are waiting; one the user asked for (rename, formatting) is not
    /// limited, so a backlog of automatic requests cannot refuse it.
    func request<Params: Encodable & Sendable>(
        _ method: String, params: Params, timeout: Duration? = .seconds(5), limited: Bool = true
    ) async throws -> Data {
        try Task.checkCancellation()
        guard !isClosed else { throw Failure.closed }
        guard !limited || limitedIDs.count < Self.maximumLimitedRequests else { throw Failure.tooManyRequests }
        let id = Self.requestPrefix + UUID().uuidString
        let message = JSONRPCRequest(id: .stringId(id), method: method, params: params)
        let data = try JSONEncoder().encode(message)
        if limited { limitedIDs.insert(id) }
        defer { limitedIDs.remove(id) }
        let timeout = timeout.map { timeout in
            Task {
                do {
                    try await Task.sleep(for: timeout)
                    await cancel(id, reason: Failure.timedOut)
                } catch {}
            }
        }
        defer { timeout?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                Task {
                    guard pending[id] != nil else { return }
                    do {
                        try await write(data)
                    } catch {
                        pending.removeValue(forKey: id)?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancel(id, reason: CancellationError()) }
        }
    }

    func close() {
        isClosed = true
        let requests = pending
        pending.removeAll()
        for continuation in requests.values {
            continuation.resume(throwing: Failure.closed)
        }
        for id in unanswered { fail(id, reason: Failure.closed) }
    }

    private func cancel(_ id: String, reason: any Error) async {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: reason)
        let notification = JSONRPCNotification(method: "$/cancelRequest", params: ["id": id])
        guard let data = try? JSONEncoder().encode(notification) else { return }
        try? await write(data)
    }

    private enum Failure: Error {
        case invalidResponse, tooManyRequests, timedOut, closed
    }
}

/// The `error` a server answered a request with, such as -32800 (cancelled) or -32801 (content modified).
public struct LSPServerError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: Int
    public let message: String

    public var description: String { "Language server error \(code): \(message)" }
}
