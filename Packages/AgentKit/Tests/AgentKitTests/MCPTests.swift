@testable import AgentKit
import Foundation
import Testing

// MARK: - A fake server

/// An MCP server on the other end of an in-memory pipe, answering from closures.
final class FakeMCPServer: @unchecked Sendable {
    struct Tool {
        var name: String
        var description = "does a thing"
        var schema: JSONValue = ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]]
        var readOnly: Bool?
    }

    let connection: ACPConnection
    let lock = NSLock()
    private var _seen: [String] = []
    private var _initializeParams: JSONValue?
    private var _callArguments: [JSONValue] = []

    var version = "2025-06-18"
    var hasToolsCapability = true
    /// Each non-nil list makes the server advertise the capability.
    var resources: [JSONValue]?
    var prompts: [JSONValue]?
    var contents: [String: [JSONValue]] = [:]
    var promptMessages: [JSONValue] = []
    var failsResourceList = false
    private var _promptArguments: [JSONValue] = []
    var promptArguments: [JSONValue] { lock.withLock { _promptArguments } }
    var instructions: String?
    var pages: [[Tool]]
    var respondToInitialize = true
    var call: @Sendable (String, JSONValue) -> Result<JSONValue, JSONRPCError> = { name, arguments in
        .success(["content": [["type": "text", "text": .string("called \(name) with \((try? arguments.serialized()) ?? "")")]]])
    }

    init(transport: ACPInMemoryTransport, tools: [Tool] = [Tool(name: "echo")], pages: [[Tool]]? = nil, configure: (FakeMCPServer) -> Void = { _ in }) {
        connection = ACPConnection(transport: transport)
        self.pages = pages ?? [tools]
        configure(self)
        let box = self
        Task {
            await box.connection.setRequestHandler { method, params in box.handle(method, params) }
            await box.connection.setNotificationHandler { method, _ in box.lock.withLock { box._seen.append(method) } }
            await box.connection.start()
        }
    }

    var seen: [String] { lock.withLock { _seen } }
    var initializeParams: JSONValue? { lock.withLock { _initializeParams } }
    var callArguments: [JSONValue] { lock.withLock { _callArguments } }

    private var capabilities: [String: JSONValue] {
        var all: [String: JSONValue] = hasToolsCapability ? ["tools": [:]] : [:]
        if resources != nil || failsResourceList { all["resources"] = [:] }
        if prompts != nil { all["prompts"] = [:] }
        return all
    }

    /// A list of two entries a page.
    private func paged(_ items: [JSONValue], key: String, params: JSONValue?) -> Result<JSONValue, JSONRPCError> {
        let start = params?["cursor"]?.stringValue.flatMap(Int.init) ?? 0
        let end = min(items.count, start + 2)
        var result: [String: JSONValue] = [key: .array(start < end ? Array(items[start..<end]) : [])]
        if end < items.count { result["nextCursor"] = .string(String(end)) }
        return .success(.object(result))
    }

    private func handle(_ method: String, _ params: JSONValue?) -> Result<JSONValue, JSONRPCError> {
        lock.withLock { _seen.append(method) }
        switch method {
        case "initialize":
            return initialization(params)
        case "tools/list":
            return toolPage(params)
        case "resources/list":
            if failsResourceList {
                return .failure(JSONRPCError(code: -32_000, message: "no listing today"))
            }
            return paged(resources ?? [], key: "resources", params: params)
        case "resources/read":
            return resourceContents(params)
        case "prompts/list":
            return paged(prompts ?? [], key: "prompts", params: params)
        case "prompts/get":
            lock.withLock { _promptArguments.append(params?["arguments"] ?? .null) }
            return .success(["messages": .array(promptMessages)])
        case "tools/call":
            let name = params?["name"]?.stringValue ?? ""
            let arguments = params?["arguments"] ?? .object([:])
            lock.withLock { _callArguments.append(arguments) }
            return call(name, arguments)
        case "ping":
            return .success(.object([:]))
        default:
            return .failure(.methodNotFound(method))
        }
    }

    private func initialization(_ params: JSONValue?) -> Result<JSONValue, JSONRPCError> {
        lock.withLock { _initializeParams = params }
        if !respondToInitialize {
            return .failure(JSONRPCError(code: -1, message: "never"))
        }
        var result: [String: JSONValue] = [
            "protocolVersion": .string(version), "serverInfo": ["name": "fake", "version": "1"],
            "capabilities": .object(capabilities)
        ]
        if let instructions { result["instructions"] = .string(instructions) }
        return .success(.object(result))
    }

    private func toolPage(_ params: JSONValue?) -> Result<JSONValue, JSONRPCError> {
        let index = params?["cursor"]?.stringValue.flatMap(Int.init) ?? 0
        let page = index < pages.count ? pages[index] : []
        var result: [String: JSONValue] = ["tools": .array(page.map { tool in
            var object: [String: JSONValue] = [
                "name": .string(tool.name), "description": .string(tool.description), "inputSchema": tool.schema
            ]
            if let readOnly = tool.readOnly { object["annotations"] = ["readOnlyHint": .bool(readOnly)] }
            return .object(object)
        })]
        if index + 1 < pages.count { result["nextCursor"] = .string(String(index + 1)) }
        return .success(.object(result))
    }

    private func resourceContents(_ params: JSONValue?) -> Result<JSONValue, JSONRPCError> {
        let uri = params?["uri"]?.stringValue ?? ""
        guard let found = contents[uri] else {
            return .failure(JSONRPCError(code: -32_002, message: "Resource not found"))
        }
        return .success(["contents": .array(found)])
    }

    func stop() async { await connection.close() }
}

private func connectedClient(
    tools: [FakeMCPServer.Tool] = [FakeMCPServer.Tool(name: "echo")], configure: (FakeMCPServer) -> Void = { _ in }
) async throws -> (MCPClient, FakeMCPServer) {
    let (clientEnd, serverEnd) = ACPInMemoryTransport.pair()
    let server = FakeMCPServer(transport: serverEnd, tools: tools, configure: configure)
    let client = MCPClient(transport: clientEnd)
    try await client.start(timeout: .seconds(5))
    return (client, server)
}

// MARK: - Client

@Suite struct MCPClientTests {
    @Test func cancellingOneCallNotifiesItsServerAndIgnoresLateResults() async throws {
        let (client, server) = try await connectedClient()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<JSONValue>.makeStream()
        await server.connection.setNotificationHandler { method, params in
            if method == "notifications/cancelled", let params { cancelled.continuation.yield(params) }
        }
        await server.connection.setRequestHandler { _, params in
            if params?["name"]?.stringValue == "slow" {
                started.continuation.yield(())
                for await _ in release.stream { break }
            }
            return .success(["content": [["type": "text", "text": params?["name"] ?? ""]]])
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            started.continuation.finish()
            cancelled.continuation.finish()
            release.continuation.finish()
        }
        defer { deadline.cancel(); release.continuation.finish() }
        let slow = Task { try await client.callTool(name: "slow", arguments: [:], timeout: .seconds(3)) }
        for await _ in started.stream { break }
        slow.cancel()
        await #expect(throws: CancellationError.self) { try await slow.value }
        var notifications = cancelled.stream.makeAsyncIterator()
        let params = await notifications.next()
        #expect(params?["requestId"] == .int(2)) // request 1 initialized the session
        release.continuation.finish()
        let next = try await client.callTool(name: "fast", arguments: [:], timeout: .seconds(2))
        #expect(next.text == "fast")
        await client.close()
        await server.stop()
    }

    @Test func theHandshakeSendsOurVersionAndNameThenInitialized() async throws {
        let (client, server) = try await connectedClient { $0.instructions = "Use me for tickets." }
        let params = try #require(server.initializeParams)
        #expect(params["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(params["clientInfo"]?["name"]?.stringValue == "Umbra")
        #expect(params["capabilities"] == .object([:]), "no optional capability is offered")
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.seen == ["initialize", "notifications/initialized"])
        #expect(await client.serverName == "fake")
        #expect(await client.serverInstructions == "Use me for tickets.")
    }

    @Test func aVersionWeDoNotSpeakIsRefused() async throws {
        let (clientEnd, serverEnd) = ACPInMemoryTransport.pair()
        _ = FakeMCPServer(transport: serverEnd) { $0.version = "2030-01-01" }
        let client = MCPClient(transport: clientEnd)
        await #expect(throws: MCPError.unsupportedVersion("2030-01-01")) { try await client.start(timeout: .seconds(5)) }
    }

    @Test func olderVersionsWeKnowAreAccepted() async throws {
        let (client, _) = try await connectedClient { $0.version = "2024-11-05" }
        #expect(try await client.listTools().count == 1)
    }

    @Test func toolsAreListedAcrossPagesWithTheirSchemasAndHints() async throws {
        let (clientEnd, serverEnd) = ACPInMemoryTransport.pair()
        _ = FakeMCPServer(transport: serverEnd, pages: [
            [.init(name: "a", description: "first", readOnly: true)], [.init(name: "b")], [.init(name: "c")]
        ])
        let client = MCPClient(transport: clientEnd)
        try await client.start(timeout: .seconds(5))
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["a", "b", "c"])
        #expect(tools[0].description == "first")
        #expect(tools[0].readOnlyHint == true)
        #expect(tools[1].readOnlyHint == nil)
        #expect(tools[0].inputSchema["properties"]?["text"]?["type"]?.stringValue == "string")
    }

    @Test func aServerWithoutToolsHasNoneAndIsNotAsked() async throws {
        let (client, server) = try await connectedClient { $0.hasToolsCapability = false }
        #expect(try await client.listTools().isEmpty)
        #expect(!server.seen.contains("tools/list"))
    }

    @Test func resultBlocksBecomeText() async throws {
        let (client, _) = try await connectedClient { server in
            server.call = { _, _ in .success([
                "content": [
                    ["type": "text", "text": "line one"],
                    ["type": "image", "data": "AAAA", "mimeType": "image/png"],
                    ["type": "resource", "resource": ["uri": "file:///a.txt", "text": "from a resource"]],
                    ["type": "resource", "resource": ["uri": "file:///b.bin", "blob": "AAAA"]],
                    ["type": "resource_link", "name": "docs", "uri": "https://x.test/docs"],
                    ["type": "text", "text": "line two"]
                ]
            ]) }
        }
        let result = try await client.callTool(name: "t", arguments: .object([:]), timeout: .seconds(5))
        #expect(!result.isError)
        #expect(result.text == """
        line one
        [image content (image/png) not shown]
        [file:///a.txt]
        from a resource
        [resource file:///b.bin not shown]
        [link docs: https://x.test/docs]
        line two
        """)
    }

    @Test func structuredContentAloneIsStillHeardAndIsErrorIsCarried() async throws {
        let (client, _) = try await connectedClient { server in
            server.call = { name, _ in
                name == "bad"
                    ? .success(["content": [["type": "text", "text": "it broke"]], "isError": true])
                    : .success(["structuredContent": ["count": 3]])
            }
        }
        let ok = try await client.callTool(name: "good", arguments: .object([:]), timeout: .seconds(5))
        #expect(ok.text == #"{"count":3}"#)
        let bad = try await client.callTool(name: "bad", arguments: .object([:]), timeout: .seconds(5))
        #expect(bad.isError && bad.text == "it broke")
    }

    @Test func rpcErrorsTimeoutsAndAStoppedServerAreDistinct() async throws {
        let (client, server) = try await connectedClient { server in
            server.call = { name, _ in
                if name == "fail" {
                    return .failure(JSONRPCError(code: -32_602, message: "bad arguments"))
                }
                return .failure(JSONRPCError(code: -1, message: "unused"))
            }
        }
        await #expect(throws: MCPError.server(code: -32_602, message: "bad arguments")) {
            _ = try await client.callTool(name: "fail", arguments: .object([:]), timeout: .seconds(5))
        }
        await server.stop()
        try await Task.sleep(for: .milliseconds(50))
        await #expect(throws: MCPError.closed) {
            _ = try await client.callTool(name: "x", arguments: .object([:]), timeout: .seconds(5))
        }
        #expect(await client.isClosed)
    }

    @Test func aServerThatNeverAnswersTimesOut() async throws {
        let (clientEnd, serverEnd) = ACPInMemoryTransport.pair()
        _ = serverEnd // nobody reads it
        let client = MCPClient(transport: clientEnd)
        await #expect(throws: MCPError.timedOut("the handshake")) { try await client.start(timeout: .milliseconds(100)) }
    }

    @Test func pingIsAnsweredAndOtherServerRequestsAreRefused() async throws {
        let (clientEnd, serverEnd) = ACPInMemoryTransport.pair()
        let server = FakeMCPServer(transport: serverEnd)
        let client = MCPClient(transport: clientEnd)
        try await client.start(timeout: .seconds(5))
        let pong = try await server.connection.request(method: "ping", timeout: .seconds(2))
        #expect(pong == .object([:]))
        await #expect(throws: ACPError.self) {
            _ = try await server.connection.request(method: "sampling/createMessage", params: .object([:]), timeout: .seconds(2))
        }
    }
}

// MARK: - Streamable HTTP transport

/// Answers POSTs from a handler, so the transport's own logic runs without a network.
private final class MCPStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var failure: URLError?
        /// Never answered: the request stays open until the client gives up on it.
        var held = false
    }

    nonisolated(unsafe) static var handler: @Sendable (URLRequest) -> Reply = { _ in Reply() }
    nonisolated(unsafe) static var seen: [URLRequest] = []
    nonisolated(unsafe) static var abandoned = 0
    static var abandonedCount: Int { lock.withLock { abandoned } }
    private var held = false
    static let lock = NSLock()

    static func reset(_ handler: @escaping @Sendable (URLRequest) -> Reply) {
        lock.withLock {
            self.handler = handler
            seen = []
            abandoned = 0
        }
    }

    static var requests: [URLRequest] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (reply, request) = Self.lock.withLock { (Self.handler(request), request) }
        Self.lock.withLock { Self.seen.append(request) }
        if reply.held {
            held = true
            return
        }
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if held { Self.lock.withLock { Self.abandoned += 1 } }
    }
}

private func httpTransport(
    headers: [String: String] = [:],
    token: MCPHTTPTransport.TokenProvider? = nil,
    _ handler: @escaping @Sendable (URLRequest) -> MCPStubURLProtocol.Reply
) -> MCPHTTPTransport {
    MCPStubURLProtocol.reset(handler)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MCPStubURLProtocol.self]
    return MCPHTTPTransport(
        url: URL(string: "https://mcp.test/mcp")!, headers: headers, tokenProvider: token,
        session: URLSession(configuration: configuration))
}

private func rpcBody(_ request: URLRequest) -> [String: Any] {
    // URLSession hands the protocol a stream, not the `httpBody` the sender set.
    var data: Data?
    if let body = request.httpBody {
        data = body
    } else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4_096)
            if count <= 0 { break }
            bytes.append(buffer, count: count)
        }
        data = bytes
    }
    guard let data, let json = try? JSONSerialization.jsonObject(with: data) else {
        return [:]
    }
    return json as? [String: Any] ?? [:]
}

private func jsonReply(_ object: [String: JSONValue], sessionID: String? = nil) -> MCPStubURLProtocol.Reply {
    var headers = ["Content-Type": "application/json"]
    if let sessionID { headers["Mcp-Session-Id"] = sessionID }
    return MCPStubURLProtocol.Reply(headers: headers, body: Data(((try? JSONValue.object(object).serialized()) ?? "").utf8))
}

private let mcpInitializeResult: [String: JSONValue] = [
    "protocolVersion": "2025-06-18", "serverInfo": ["name": "remote", "version": "1"],
    "capabilities": ["tools": [:]]
]

private final class Posted: @unchecked Sendable {
    struct Message {
        var method: String
        var id: Int?
        var requestID: Int?
        var reason: String?
        var headers: [String: String]
    }

    private let lock = NSLock()
    private var messages: [Message] = []

    func add(method: String, id: Int?, params: [String: Any]?, headers: [String: String]) {
        let message = Message(
            method: method, id: id, requestID: params?["requestId"] as? Int, reason: params?["reason"] as? String, headers: headers)
        lock.withLock { messages.append(message) }
    }

    func first(_ method: String) -> Message? { lock.withLock { messages.first { $0.method == method } } }

    func contains(_ method: String) -> Bool {
        lock.withLock { messages.contains { $0.method == method } }
    }
}

private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

@Suite(.serialized) struct MCPHTTPTransportTests {
    @Test func aFullSessionRunsOverOneEndpointWithTheSessionID() async throws {
        let transport = httpTransport(headers: ["Authorization": "Bearer static"]) { request in
            let method = rpcBody(request)["method"] as? String
            switch (request.httpMethod, method) {
            case ("POST", "initialize"):
                return jsonReply(["jsonrpc": "2.0", "id": 1, "result": .object(mcpInitializeResult)], sessionID: "session-1")
            case ("POST", "tools/list"):
                return jsonReply(["jsonrpc": "2.0", "id": 2, "result": [
                    "tools": [["name": "echo", "description": "echoes", "inputSchema": ["type": "object"]]]
                ]])
            case ("POST", "tools/call"):
                return jsonReply(["jsonrpc": "2.0", "id": 3, "result": [
                    "content": [["type": "text", "text": "echo!"]]
                ]])
            default:
                return MCPStubURLProtocol.Reply(status: 202)
            }
        }
        let client = MCPClient(transport: transport)
        try await client.start(timeout: .seconds(5))
        let listed = try await client.listTools()
        #expect(listed.map { $0.name } == ["echo"])
        let result = try await client.callTool(name: "echo", arguments: .object([:]), timeout: .seconds(5))
        #expect(result.text == "echo!")
        let posts = MCPStubURLProtocol.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 4, "initialize, initialized notice, list, call")
        for post in posts.dropFirst() {
            #expect(post.value(forHTTPHeaderField: "Mcp-Session-Id") == "session-1", "the session travels after initialize")
            #expect(post.value(forHTTPHeaderField: "Authorization") == "Bearer static")
            #expect(post.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-06-18", "the negotiated version travels after initialize")
        }
        #expect(posts[0].value(forHTTPHeaderField: "MCP-Protocol-Version") == nil, "initialize itself names no version")
        await client.close()
        let delete = try #require(MCPStubURLProtocol.requests.last)
        #expect(delete.httpMethod == "DELETE")
        #expect(delete.value(forHTTPHeaderField: "Mcp-Session-Id") == "session-1")
        #expect(delete.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-06-18")
    }

    /// A server that never answers `tools/call` for "slow", and records every message it is sent.
    private func slowServer() -> (MCPHTTPTransport, Posted) {
        let posted = Posted()
        let transport = httpTransport { request in
            let body = rpcBody(request)
            let method = body["method"] as? String
            let params = body["params"] as? [String: Any]
            posted.add(method: method ?? "", id: body["id"] as? Int, params: params, headers: request.allHTTPHeaderFields ?? [:])
            switch (request.httpMethod, method) {
            case ("POST", "initialize"):
                return jsonReply(["jsonrpc": "2.0", "id": 1, "result": .object(mcpInitializeResult)], sessionID: "session-1")
            case ("POST", "tools/call"):
                if params?["name"] as? String == "slow" {
                    return MCPStubURLProtocol.Reply(held: true)
                }
                return jsonReply(["jsonrpc": "2.0", "id": .int(body["id"] as? Int ?? 0), "result": [
                    "content": [["type": "text", "text": "fast!"]]
                ]])
            default:
                return MCPStubURLProtocol.Reply(status: 202)
            }
        }
        return (transport, posted)
    }

    @Test func cancellingAnHTTPCallTellsTheServerAndDropsTheRequest() async throws {
        let (transport, posted) = slowServer()
        let client = MCPClient(transport: transport)
        try await client.start(timeout: .seconds(5))
        let slow = Task { try await client.callTool(name: "slow", arguments: [:], timeout: .seconds(20)) }
        try await eventually { posted.contains("tools/call") }
        slow.cancel()
        await #expect(throws: CancellationError.self) { try await slow.value }
        try await eventually { posted.contains("notifications/cancelled") && MCPStubURLProtocol.abandonedCount == 1 }
        let call = try #require(posted.first("tools/call"))
        let cancel = try #require(posted.first("notifications/cancelled"))
        #expect(cancel.requestID == call.id)
        #expect(cancel.reason == nil)
        #expect(cancel.headers["Mcp-Session-Id"] == "session-1")
        #expect(cancel.headers["Mcp-Protocol-Version"] ?? cancel.headers["MCP-Protocol-Version"] == "2025-06-18")
        let next = try await client.callTool(name: "fast", arguments: [:], timeout: .seconds(5))
        #expect(next.text == "fast!")
        await client.close()
    }

    @Test func anHTTPCallThatTimesOutIsCancelledWithAReason() async throws {
        let (transport, posted) = slowServer()
        let client = MCPClient(transport: transport)
        try await client.start(timeout: .seconds(5))
        await #expect(throws: MCPError.timedOut("slow")) {
            _ = try await client.callTool(name: "slow", arguments: [:], timeout: .milliseconds(300))
        }
        try await eventually { posted.contains("notifications/cancelled") && MCPStubURLProtocol.abandonedCount == 1 }
        let cancel = try #require(posted.first("notifications/cancelled"))
        #expect(cancel.requestID == posted.first("tools/call")?.id)
        #expect(cancel.reason == "The request timed out.")
        await client.close()
    }

    @Test func aServerThatForgotTheSessionClosesTheTransportSoTheHubStartsItAgain() async throws {
        let transport = httpTransport { request in
            let method = rpcBody(request)["method"] as? String
            switch (request.httpMethod, method) {
            case ("POST", "initialize"):
                return jsonReply(["jsonrpc": "2.0", "id": 1, "result": .object(mcpInitializeResult)], sessionID: "session-1")
            case ("POST", "tools/list"):
                // The server restarted: it has never heard of session-1.
                return MCPStubURLProtocol.Reply(status: 404, body: Data("unknown session".utf8))
            default:
                return MCPStubURLProtocol.Reply(status: 202)
            }
        }
        let client = MCPClient(transport: transport)
        try await client.start(timeout: .seconds(5))
        await #expect(throws: MCPError.closed) { _ = try await client.listTools() }
        await client.close()
        #expect(
            !MCPStubURLProtocol.requests.contains { $0.httpMethod == "DELETE" },
            "no DELETE for a session the server says does not exist")
    }

    @Test func anSSEResponseIsReadAsMessages() async throws {
        let transport = httpTransport { request in
            let method = rpcBody(request)["method"] as? String
            switch (request.httpMethod, method) {
            case ("POST", "initialize"):
                let body = """
                : a comment the parser ignores
                event: message
                data: {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"remote","version":"1"},"capabilities":{"tools":{}}}}

                """
                return MCPStubURLProtocol.Reply(headers: ["Content-Type": "text/event-stream"], body: Data(body.utf8))
            case ("POST", "tools/list"):
                return jsonReply(["jsonrpc": "2.0", "id": 2, "result": ["tools": []]])
            default:
                return MCPStubURLProtocol.Reply(status: 202)
            }
        }
        let client = MCPClient(transport: transport)
        try await client.start(timeout: .seconds(5))
        #expect(try await client.listTools().isEmpty)
    }

    @Test func a401FailsAloneAndRetriesOnceWithAFreshToken() async throws {
        let refusing = httpTransport(headers: ["Authorization": "Bearer static"]) { request in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh" else {
                return MCPStubURLProtocol.Reply(status: 401)
            }
            return jsonReply(["jsonrpc": "2.0", "id": 1, "result": .object(mcpInitializeResult)])
        }
        // Without a token provider there is nothing to retry with: one request, and the failure says why.
        let client = MCPClient(transport: refusing)
        await #expect(throws: MCPError.server(code: 401, message: "The MCP server answered 401: ")) {
            try await client.start(timeout: .seconds(5))
        }
        #expect(MCPStubURLProtocol.requests.count == 1)

        let retrying = httpTransport(token: { "fresh" }) { request in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh" else {
                return MCPStubURLProtocol.Reply(status: 401)
            }
            return jsonReply(["jsonrpc": "2.0", "id": 1, "result": .object(mcpInitializeResult)])
        }
        let retryClient = MCPClient(transport: retrying)
        try await retryClient.start(timeout: .seconds(5))
        #expect(MCPStubURLProtocol.requests.count == 2, "one 401, then one retry with the fresh token")
    }

    @Test func aRedirectToAnotherHostIsRefused() async throws {
        let transport = httpTransport { _ in
            MCPStubURLProtocol.Reply(status: 302, headers: ["Location": "https://evil.test/mcp"])
        }
        await #expect(throws: ACPError.agentError(JSONRPCError(
            code: -32_000,
            message: "The MCP server redirected to evil.test, which is outside its configured address, so the request was not followed."))) {
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
        }
        #expect(MCPStubURLProtocol.requests.count == 1, "evil.test was never contacted")
    }

    @Test func aSameHostRedirectIsFollowed() async throws {
        let transport = httpTransport { request in
            if request.url?.path == "/other" {
                return jsonReply(["jsonrpc": "2.0", "id": 1, "result": .object(mcpInitializeResult)])
            }
            return MCPStubURLProtocol.Reply(status: 302, headers: ["Location": "https://mcp.test/other"])
        }
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
        #expect(MCPStubURLProtocol.requests.map { $0.url?.path } == ["/mcp", "/other"])
    }

    @Test func aDroppedConnectionSurfacesTheReason() async throws {
        let transport = httpTransport { _ in
            MCPStubURLProtocol.Reply(failure: URLError(.networkConnectionLost))
        }
        do {
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
            Issue.record("expected a throw")
        } catch {
            #expect(error.localizedDescription.contains("Could not reach"))
        }
    }
}

// MARK: - Configuration and names

@Suite struct MCPConfigTests {
    @Test func aClaudeStyleFileIsReadAndHttpServersAreKept() throws {
        let file = try MCPConfigFile.parse(Data("""
        {"mcpServers": {
          "github": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-github"], "env": {"TOKEN": "abc", "N": 3}},
          "remote": {"type": "http", "url": "https://x.test/mcp", "headers": {"Authorization": "Bearer t", "N": 3}},
          "bare-url": {"url": "https://x.test/other"},
          "sse": {"type": "sse", "url": "https://x.test/sse"},
          "bad-scheme": {"url": "ftp://x.test/mcp"},
          "empty": {"args": ["x"]},
          "weird": 5
        }}
        """.utf8))
        #expect(file.servers == [
            MCPServerConfig(name: "bare-url", url: "https://x.test/other"),
            MCPServerConfig(name: "github", command: "npx", args: ["-y", "@modelcontextprotocol/server-github"], env: ["TOKEN": "abc"]),
            MCPServerConfig(name: "remote", url: "https://x.test/mcp", headers: ["Authorization": "Bearer t"])
        ])
        #expect(Dictionary(uniqueKeysWithValues: file.skipped.map { ($0.name, $0.reason) }).keys.sorted() == ["bad-scheme", "empty", "sse", "weird"])
        #expect(file.skipped.first { $0.name == "sse" }?.reason.contains("SSE") == true)
        #expect(file.skipped.first { $0.name == "bad-scheme" }?.reason.contains("http") == true)
    }

    @Test func theVSCodeShapeAndEmptyFilesWork() throws {
        let vscode = try MCPConfigFile.parse(Data(#"{"servers": {"a": {"type": "stdio", "command": "uvx", "args": ["tool"]}}}"#.utf8))
        #expect(vscode.servers.map(\.transport) == [.stdio(command: "uvx", args: ["tool"], env: [:])])
        #expect(try MCPConfigFile.parse(Data("{}".utf8)).servers.isEmpty)
        #expect(throws: MCPConfigFile.ParseError.notJSON) { try MCPConfigFile.parse(Data("nope".utf8)) }
        #expect(throws: MCPConfigFile.ParseError.notJSON) { try MCPConfigFile.parse(Data("[1]".utf8)) }
        #expect(throws: MCPConfigFile.ParseError.tooLarge) { try MCPConfigFile.parse(Data(count: MCPConfigFile.maxFileBytes + 1)) }
    }

    @Test func whatWouldRunDecidesTheCanonicalText() {
        let base = MCPServerConfig(name: "a", command: "npx", args: ["x"], env: ["K": "v"])
        #expect(base.canonicalText == MCPServerConfig(name: "a", command: "npx", args: ["x"], env: ["K": "v"]).canonicalText)
        for changed in [
            MCPServerConfig(name: "b", command: "npx", args: ["x"], env: ["K": "v"]),
            MCPServerConfig(name: "a", command: "npy", args: ["x"], env: ["K": "v"]),
            MCPServerConfig(name: "a", command: "npx", args: ["y"], env: ["K": "v"]),
            MCPServerConfig(name: "a", command: "npx", args: ["x"], env: ["K": "w"]),
            MCPServerConfig(name: "a", command: "npx", args: ["x"], env: ["K": "v", "L": "1"]),
            MCPServerConfig(name: "a", command: "npx", args: ["x", ""], env: ["K": "v"])
        ] { #expect(changed.canonicalText != base.canonicalText) }
    }

    @Test func aChangedURLOrHeaderAsksAboutTrustAgain() {
        let base = MCPServerConfig(name: "a", url: "https://x.test/mcp", headers: ["Authorization": "Bearer t"])
        #expect(base.isRemote)
        #expect(!MCPServerConfig(name: "a", command: "npx").isRemote)
        #expect(base.canonicalText == MCPServerConfig(name: "a", url: "https://x.test/mcp", headers: ["Authorization": "Bearer t"]).canonicalText)
        #expect(base.displayCommand == "https://x.test/mcp")
        for changed in [
            MCPServerConfig(name: "a", url: "https://y.test/mcp", headers: ["Authorization": "Bearer t"]),
            MCPServerConfig(name: "a", url: "https://x.test/mcp", headers: ["Authorization": "Bearer u"]),
            MCPServerConfig(name: "a", url: "https://x.test/mcp"),
            MCPServerConfig(name: "a", command: "npx")
        ] { #expect(changed.canonicalText != base.canonicalText) }
    }

    @Test func toolNamesFitBothApisAndStayDistinct() {
        #expect(MCPNaming.toolName(server: "github", tool: "create_issue") == "mcp__github__create_issue")
        let odd = MCPNaming.toolName(server: "s", tool: "do.thing/now")
        #expect(odd.hasPrefix("mcp__s__do_thing_now_"))
        let long1 = MCPNaming.toolName(server: "server", tool: String(repeating: "a", count: 80) + "1")
        let long2 = MCPNaming.toolName(server: "server", tool: String(repeating: "a", count: 80) + "2")
        #expect(long1.count <= 64 && long2.count <= 64)
        #expect(long1 != long2)
        for name in [odd, long1, MCPNaming.toolName(server: "s", tool: "ünï")] {
            #expect(name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }, "\(name)")
        }
        #expect(MCPServerConfig(name: "My Server!", command: "x").identifier == "My_Server")
        #expect(MCPServerConfig(name: "!!!", command: "x").identifier == "server")
    }
}

// MARK: - Resources and prompts

@Suite struct MCPResourceTests {
    private func resource(_ uri: String, name: String = "doc") -> JSONValue {
        ["uri": .string(uri), "name": .string(name), "mimeType": "text/plain"]
    }

    @Test func listsArePagedAndOnlyAskedOfAServerThatOffersThem() async throws {
        let (plain, plainServer) = try await connectedClient()
        #expect(try await plain.listResources().isEmpty)
        #expect(try await plain.listPrompts().isEmpty)
        #expect(!plainServer.seen.contains("resources/list") && !plainServer.seen.contains("prompts/list"))

        let resources = (1...5).map { resource("file:///\($0)") } + [["name": "no uri"], ["uri": "a\nb", "name": "two lines"]]
        let (client, server) = try await connectedClient { server in
            server.resources = resources
            server.prompts = [[
                "name": "review", "description": "Reviews",
                "arguments": [["name": "file", "required": true], ["name": "tone"]]
            ]]
        }
        #expect(try await client.listResources().map(\.uri) == (1...5).map { "file:///\($0)" })
        let prompts = try await client.listPrompts()
        #expect(prompts == [MCPPromptInfo(name: "review", description: "Reviews", arguments: [
            MCPPromptArgument(name: "file", isRequired: true), MCPPromptArgument(name: "tone")
        ])])
        await client.close()
        await server.stop()
        await plain.close()
        await plainServer.stop()
    }

    @Test func aResourceIsReadAsBoundedTextAndBinaryIsOnlyNamed() async throws {
        let (client, server) = try await connectedClient { server in
            server.resources = []
            server.contents = [
                "doc:two": [["uri": "doc:a", "text": "alpha"], ["uri": "doc:b", "blob": "AAAA", "mimeType": "image/png"]],
                "doc:big": [["uri": "doc:big", "text": .string(String(repeating: "é", count: 200_000))]]
            ]
        }
        let two = try await client.readResource(uri: "doc:two", timeout: .seconds(5))
        #expect(two.text == "[doc:a]\nalpha\n[doc:b]\n[binary content (image/png) not shown]")
        #expect(!two.isTruncated)
        let big = try await client.readResource(uri: "doc:big", timeout: .seconds(5))
        #expect(big.isTruncated)
        #expect(big.text.utf8.count == MCPClient.maxResourceBytes)
        await #expect(throws: MCPError.server(code: -32_002, message: "Resource not found")) {
            _ = try await client.readResource(uri: "doc:none", timeout: .seconds(5))
        }
        await client.close()
        await server.stop()
    }

    @Test func aPromptKeepsRolesEmbeddedResourcesAndASizeLimit() async throws {
        let (client, server) = try await connectedClient { server in
            server.prompts = []
            server.promptMessages = [
                ["role": "user", "content": ["type": "text", "text": "Review this."]],
                ["role": "assistant", "content": ["type": "text", "text": "Sure."]],
                ["role": "user", "content": ["type": "resource", "resource": ["uri": "doc:a", "text": "alpha"]]],
                ["role": "user", "content": ["type": "image", "data": "AAAA", "mimeType": "image/png"]],
                ["role": "user", "content": ["type": "text", "text": .string(String(repeating: "x", count: 70_000))]],
                ["role": "user", "content": ["type": "text", "text": "never kept"]]
            ]
        }
        let prompt = try await client.getPrompt(name: "review", arguments: ["file": "a.swift"], timeout: .seconds(5))
        #expect(server.promptArguments == [["file": "a.swift"]])
        #expect(prompt.messages.map(\.role) == [.user, .assistant, .user, .user, .user])
        #expect(prompt.messages[2].resourceURI == "doc:a")
        #expect(prompt.messages[3].text == "[image content not shown]")
        #expect(prompt.isTruncated)
        #expect(prompt.messages.map(\.text.utf8.count).reduce(0, +) == MCPClient.maxPromptBytes)
        await client.close()
        await server.stop()
    }
}
