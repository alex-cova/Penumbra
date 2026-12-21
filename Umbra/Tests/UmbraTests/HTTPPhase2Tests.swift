import Foundation
import XCTest
@testable import Umbra

final class HTTPNamedRequestTests: XCTestCase {
    func testNameAppliesToTheNextRequest() throws {
        let text = """
        # @name login
        POST https://example.com/login

        ###
        GET https://example.com/me
        """
        let login = try HTTPRequestParser.makeBlueprint(text: text, caretUTF16Offset: 0, fileURL: nil)
        XCTAssertEqual(login.name, "login")
        let meOffset = (text as NSString).range(of: "GET https://example.com/me").location
        let me = try HTTPRequestParser.makeBlueprint(text: text, caretUTF16Offset: meOffset, fileURL: nil)
        XCTAssertNil(me.name)
        XCTAssertEqual(HTTPNamedResponses.names(in: text), ["login"])
    }

    func testNamedResponseSubstitutesStatusBodyAndHeaders() throws {
        let body = Data(#"{"token":"abc","user":{"id":7}}"#.utf8)
        let response = HTTPNamedResponse(
            statusCode: 201,
            headers: ["Location": "/users/7"],
            body: body
        )
        let text = """
        GET https://example.com/{{login.response.status}}/{{login.response.body.token}}/{{login.response.body.user.id}}
        X-Next: {{login.response.headers.Location}}
        """
        let request = try HTTPRequestParser.parse(
            text: text,
            caretUTF16Offset: 0,
            fileURL: nil,
            namedResponses: ["login": response]
        )
        XCTAssertEqual(request.url.absoluteString, "https://example.com/201/abc/7")
        XCTAssertEqual(request.headers["X-Next"], "/users/7")
    }

    func testMissingNamedResponseIsUnknown() {
        XCTAssertThrowsError(
            try HTTPRequestParser.parse(
                text: "GET https://example.com/{{login.response.status}}\n",
                caretUTF16Offset: 0,
                fileURL: nil
            )
        ) { error in
            XCTAssertEqual(error as? HTTPRequestParserError, .unknownVariable("login.response.status"))
        }
    }
}

final class IDEHTTPSupportPhase2Tests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase2StubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        Phase2StubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        Phase2StubHTTPURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    func testHistoryKeepsTheLastTwentySends() async throws {
        Phase2StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let support = IDEHTTPSupport()
        for index in 1...21 {
            support.send(
                text: "GET https://example.com/item/\(index)\n",
                caretUTF16Offset: 0,
                fileURL: nil,
                session: session
            )
            await waitUntilIdle(support)
        }
        XCTAssertEqual(support.sendHistory.count, 20)
        XCTAssertEqual(support.sendHistory.first?.url, "https://example.com/item/2")
        XCTAssertEqual(support.sendHistory.last?.url, "https://example.com/item/21")

        let first = try XCTUnwrap(support.sendHistory.first)
        support.restoreHistory(first.id)
        XCTAssertEqual(support.lastStatusCode, 200)
        XCTAssertTrue(support.responseLog.lines.contains { line in
            if case .request(let text) = line { return text.contains("/item/2") }
            return false
        })
    }

    @MainActor
    func testRunAllSendsInOrderAndHandsNamedResponsesForward() async throws {
        var seen: [String] = []
        Phase2StubHTTPURLProtocol.handler = { request in
            seen.append(request.url?.path ?? "")
            if request.url?.path == "/login" {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"token":"from-login"}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer from-login")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data())
        }
        let text = """
        # @name login
        POST https://example.com/login

        ###
        GET https://example.com/me
        Authorization: Bearer {{login.response.body.token}}
        """
        let support = IDEHTTPSupport()
        support.runAll(text: text, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertEqual(seen, ["/login", "/me"])
        XCTAssertEqual(support.lastStatusCode, 204)
        let notes = support.responseLog.lines.compactMap { line -> String? in
            if case .note(let text) = line { return text }
            return nil
        }
        XCTAssertTrue(notes.contains { $0.hasPrefix("#1  POST  200") })
        XCTAssertTrue(notes.contains { $0.hasPrefix("#2  GET  204") })
        XCTAssertTrue(notes.contains("Ran 2 requests, 2 passed, 0 failed"))
        XCTAssertEqual(support.namedResponses.snapshot()["login"]?.statusCode, 200)
        XCTAssertFalse(support.responseLog.lines.map(\.text).joined().contains("from-login"))
    }

    @MainActor
    func testNamedSendStoresTheResponseForTheNextRequest() async throws {
        Phase2StubHTTPURLProtocol.handler = { request in
            if request.url?.path == "/login" {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"token":"secret-token"}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/secret-token")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let support = IDEHTTPSupport()
        support.send(
            text: "# @name login\nPOST https://example.com/login\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            session: session
        )
        await waitUntilIdle(support)
        support.send(
            text: "GET https://example.com/{{login.response.body.token}}\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertEqual(support.lastStatusCode, 200)
        XCTAssertEqual(
            support.namedResponses.snapshot()["login"].flatMap { String(data: $0.body, encoding: .utf8) },
            #"{"token":"secret-token"}"#
        )
        XCTAssertTrue(support.responseLog.lines.contains { line in
            if case .request(let text) = line { return text.contains("/secret-token") }
            return false
        })
    }

    @MainActor
    private func waitUntilIdle(_ support: IDEHTTPSupport, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while support.isSending, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(support.isSending, "HTTP request did not finish")
    }
}

final class HTTPNamedCompletionTests: XCTestCase {
    func testTemplateOffersNamedResponsePathsWithoutBodyValues() async throws {
        let text = """
        # @name login
        POST https://example.com/login

        ###
        GET {{
        """
        let provider = HTTPCompletionProvider()
        provider.setNamedResponses {
            [
                "login": HTTPNamedResponse(
                    statusCode: 200,
                    headers: ["Location": "/me"],
                    body: Data(#"{"token":"hidden"}"#.utf8)
                ),
            ]
        }
        let caret = (text as NSString).range(of: "GET {{").location + 6
        let items = await provider.provide(context: makeHTTPContext(text, caret: caret))
        XCTAssertTrue(items.contains { $0.label == "login.response.status" && $0.detail == "named response" })
        XCTAssertTrue(items.contains { $0.label == "login.response.body.token" && $0.detail == "named response" })
        XCTAssertFalse(items.contains { $0.detail == "hidden" })
    }
}

private final class Phase2StubHTTPURLProtocol: URLProtocol {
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
