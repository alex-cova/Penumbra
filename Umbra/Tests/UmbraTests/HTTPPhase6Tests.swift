import EditorIntelligence
import Foundation
import XCTest
@testable import Umbra

final class HTTPSSEParserTests: XCTestCase {
    func testEventSplitJoinsDataLinesAndDispatchesOnBlankLines() {
        let text = """
        : keep-alive
        event: tick
        id: 1
        data: one

        data: two
        data: more

        """
        let events = HTTPSSE.events(in: text)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0], HTTPSSEEvent(event: "tick", id: "1", data: "one", retry: nil))
        XCTAssertEqual(events[1].data, "two\nmore")
        XCTAssertEqual(events[1].id, "1")
        XCTAssertTrue(HTTPSSE.isEventStream(contentType: "text/event-stream; charset=utf-8"))
        XCTAssertFalse(HTTPSSE.isEventStream(contentType: "application/json"))
    }
}

final class HTTPWebSocketParseTests: XCTestCase {
    func testWebSocketRequestLineIsALocationAndKeepsHeaders() throws {
        let text = """
        WEBSOCKET ws://127.0.0.1/chat
        Authorization: Bearer tok
        Cookie: sid=1

        hello
        """
        XCTAssertEqual(HTTPRequestParser.requestLocations(in: text).map(\.startLine), [1])
        let prepared = try HTTPRequestParser.parse(text: text, caretUTF16Offset: 0, fileURL: nil)
        XCTAssertEqual(prepared.method, "WEBSOCKET")
        XCTAssertEqual(prepared.url.absoluteString, "ws://127.0.0.1/chat")
        XCTAssertEqual(prepared.headers["Authorization"], "Bearer tok")
        XCTAssertEqual(prepared.headers["Cookie"], "sid=1")
        XCTAssertTrue(HTTPWebSocket.isWebSocket(prepared))
        let handshake = HTTPWebSocket.handshakeRequest(for: prepared, timeout: 5)
        XCTAssertEqual(handshake.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(handshake.value(forHTTPHeaderField: "Cookie"), "sid=1")
        XCTAssertNil(handshake.httpBody)
    }
}

final class IDEHTTPSupportPhase6Tests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase6StubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        Phase6StubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        Phase6StubHTTPURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    func testSSEEventsAppendAsTheyArrive() async throws {
        Phase6StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            let body = "data: one\n\ndata: two\n\n"
            return (response, Data(body.utf8))
        }
        let support = IDEHTTPSupport()
        support.send(
            text: "GET https://example.com/events\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            session: session
        )
        await waitUntilIdle(support)
        let log = support.responseLog.lines.map(\.text).joined(separator: "\n")
        XCTAssertTrue(log.contains("data: one"), log)
        XCTAssertTrue(log.contains("data: two"), log)
        XCTAssertEqual(support.lastStatusCode, 200)
    }

    @MainActor
    func testWebSocketTextEchoAgainstAStub() async throws {
        let stub = EchoWebSocketTransport()
        let support = IDEHTTPSupport()
        support.send(
            text: """
            WEBSOCKET ws://127.0.0.1/echo
            Authorization: Bearer tok

            """,
            caretUTF16Offset: 0,
            fileURL: nil,
            webSocket: stub
        )
        await waitUntil(support) { support.isWebSocketOpen }
        let opened = await stub.openedRequest
        XCTAssertEqual(opened?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        support.sendWebSocketText("ping")
        await waitUntil(support) {
            support.responseLog.lines.map(\.text).contains("← ping")
        }
        let log = support.responseLog.lines.map(\.text).joined(separator: "\n")
        XCTAssertTrue(log.contains("→ ping"), log)
        XCTAssertTrue(log.contains("← ping"), log)
        support.cancel()
        XCTAssertFalse(support.isWebSocketOpen)
        XCTAssertFalse(support.isSending)
    }

    @MainActor
    private func waitUntilIdle(_ support: IDEHTTPSupport, timeout: TimeInterval = 5) async {
        await waitUntil(support, timeout: timeout) { !support.isSending }
        XCTAssertFalse(support.isSending, "HTTP request did not finish")
    }

    @MainActor
    private func waitUntil(
        _ support: IDEHTTPSupport,
        timeout: TimeInterval = 5,
        _ condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }
}

final class HTTPGraphQLPhase6Tests: XCTestCase {
    func testUnknownFieldIsADiagnostic() {
        let issues = GraphQLDiagnostics.diagnose(
            document: "{ me { nope } }",
            schema: GraphQLFixtures.schema
        )
        XCTAssertTrue(issues.contains { $0.code == "graphql.unknownField" && $0.message.contains("nope") })
    }

    func testMissingRequiredArgumentAndWrongVariableType() {
        let missing = GraphQLDiagnostics.diagnose(
            document: "{ user { id } }",
            schema: GraphQLFixtures.schema
        )
        XCTAssertTrue(missing.contains { $0.code == "graphql.missingArgument" && $0.message.contains("id") })

        let provided = GraphQLDiagnostics.diagnose(
            document: "{ user(id: \"1\") { id } }",
            schema: GraphQLFixtures.schema
        )
        XCTAssertFalse(provided.contains { $0.code == "graphql.missingArgument" }, "\(provided)")

        let wrong = GraphQLDiagnostics.diagnose(
            document: """
            query($id: String!) { user(id: $id) { id } }

            {"id": 1}
            """,
            schema: GraphQLFixtures.schema
        )
        XCTAssertTrue(wrong.contains { $0.code == "graphql.variableType" })
    }

    func testHoverTextForAKnownField() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let schemaURL = directory.appendingPathComponent("schema.graphql")
        try GraphQLFixtures.sdl.write(to: schemaURL, atomically: true, encoding: .utf8)

        let store = GraphQLSchemaStore(cacheDirectory: nil)
        _ = try await store.refresh(GraphQLSchemaRequest(url: schemaURL))
        let provider = HTTPSchemaHoverProvider()
        provider.configure(store: store, globals: { [:] })
        let text = """
        ###@scheme:\(schemaURL.absoluteString)

        GRAPHQL https://example.com/graphql

        {
          me {
            id
          }
        }
        """
        let offset = (text as NSString).range(of: "\n    id").location + 5
        let result = await provider.provide(context: Self.context(text: text, offset: offset))
        let contents = try XCTUnwrap(result?.contents)
        XCTAssertTrue(contents.contains("User.id"), contents)
        XCTAssertTrue(contents.contains("ID"), contents)
        XCTAssertTrue(contents.contains("The id."), contents)
    }

    private static func context(text: String, offset: Int) -> HoverContext {
        let snapshot = TextSnapshot(version: 0, text: text)
        let position = TextPosition(line: 0, column: offset, utf16Offset: offset)
        let document = Document(
            id: DocumentID(),
            url: nil,
            displayName: "request.http",
            contentSnapshot: snapshot,
            selection: Selection(range: TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "http"
        )
        return HoverContext(
            document: document,
            cursor: Cursor(position: position),
            selection: Selection(range: TextRange(start: position, end: position))
        )
    }
}

private final class Phase6StubHTTPURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Echoes every text frame. Handshake headers are recorded from the open request.
private actor EchoWebSocketTransport: HTTPWebSocketTransport {
    private var frames: [HTTPWebSocketFrame] = []
    private var waiters: [CheckedContinuation<HTTPWebSocketFrame, Error>] = []
    private var closed = false
    private(set) var openedRequest: URLRequest?

    func open(request: URLRequest) async throws {
        openedRequest = request
        closed = false
    }

    func send(_ frame: HTTPWebSocketFrame) async throws {
        enqueue(frame)
    }

    func receive() async throws -> HTTPWebSocketFrame {
        if closed {
            throw CancellationError()
        }
        if !frames.isEmpty {
            return frames.removeFirst()
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    nonisolated func close() {
        Task { await cancel() }
    }

    private func cancel() {
        closed = true
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }

    private func enqueue(_ frame: HTTPWebSocketFrame) {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume(returning: frame)
            return
        }
        frames.append(frame)
    }
}
