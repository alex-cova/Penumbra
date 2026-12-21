import Foundation

enum HTTPWebSocketFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)

    var logText: String {
        switch self {
        case .text(let text):
            return text
        case .binary(let data):
            return "<\(data.count) bytes>"
        }
    }
}

/// A connected socket. Production uses `URLSessionWebSocketTask`; tests inject a stub.
protocol HTTPWebSocketTransport: Sendable {
    func open(request: URLRequest) async throws
    func send(_ frame: HTTPWebSocketFrame) async throws
    func receive() async throws -> HTTPWebSocketFrame
    func close()
}

/// Opens `URLSessionWebSocketTask` with the request's headers. Cookies follow the session.
actor URLSessionWebSocketTransport: HTTPWebSocketTransport {
    private let session: URLSession
    private var task: URLSessionWebSocketTask?

    init(session: URLSession) {
        self.session = session
    }

    func open(request: URLRequest) async throws {
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
    }

    func send(_ frame: HTTPWebSocketFrame) async throws {
        let task = try currentTask()
        switch frame {
        case .text(let text):
            try await task.send(.string(text))
        case .binary(let data):
            try await task.send(.data(data))
        }
    }

    func receive() async throws -> HTTPWebSocketFrame {
        let message = try await currentTask().receive()
        switch message {
        case .string(let text):
            return .text(text)
        case .data(let data):
            return .binary(data)
        @unknown default:
            return .binary(Data())
        }
    }

    nonisolated func close() {
        Task { await cancel() }
    }

    private func cancel() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func currentTask() throws -> URLSessionWebSocketTask {
        guard let task else {
            throw HTTPClientError.transport(URLError(.cancelled))
        }
        return task
    }
}

enum HTTPWebSocket {
    static func isWebSocket(_ request: HTTPPreparedRequest) -> Bool {
        request.method.caseInsensitiveCompare("WEBSOCKET") == .orderedSame
            || request.url.scheme?.lowercased() == "ws"
            || request.url.scheme?.lowercased() == "wss"
    }

    /// Handshake request: GET, the prepared headers, no body. Cookies come from the session.
    static func handshakeRequest(for request: HTTPPreparedRequest, timeout: TimeInterval) -> URLRequest {
        var urlRequest = URLRequest(url: request.url, timeoutInterval: timeout)
        urlRequest.httpMethod = "GET"
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in request.headers where name.caseInsensitiveCompare("Content-Length") != .orderedSame {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        return urlRequest
    }

    static func makeSession(
        options: HTTPRequestOptions,
        cookies: HTTPCookieJar?
    ) -> URLSession {
        let configuration = HTTPClient.configuration(
            for: options,
            cookies: cookies,
            timeout: HTTPClient.requestTimeout
        )
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: configuration)
    }
}
