import Foundation
import XCTest
@testable import Umbra

final class HTTPResponseHandlerTests: XCTestCase {
    func testParsesMixedSetAndTestHandlers() throws {
        let text = """
        POST https://example.com/login

        > {%
        client.global.set("auth_token", response.body.token);
        client.test("login ok", function() {
            client.assert(response.status === 200, "status");
            client.assert(response.body.token, "token");
        });
        %}
        """
        let request = try HTTPRequestParser.parse(text: text, caretUTF16Offset: 0, fileURL: nil)
        XCTAssertEqual(request.bindings, [HTTPResponseBinding(name: "auth_token", jsonPath: "token")])
        XCTAssertEqual(request.tests.count, 1)
        XCTAssertEqual(request.tests[0].label, "login ok")
        XCTAssertEqual(request.tests[0].assertions.map(\.condition), [
            .statusEquals(200),
            .bodyTruthy(path: "token"),
        ])
        XCTAssertNil(request.body)
    }

    func testMultilineHandlerIsNotTheBody() throws {
        let text = """
        POST https://example.com/login
        Content-Type: application/json

        {"user":"ada"}

        > {%
        client.test("created", function() {
            client.assert(response.body.user === "ada", "user");
        });
        %}
        """
        let request = try HTTPRequestParser.parse(text: text, caretUTF16Offset: 0, fileURL: nil)
        XCTAssertEqual(String(data: try XCTUnwrap(request.body), encoding: .utf8), #"{"user":"ada"}"#)
        XCTAssertEqual(request.tests.first?.assertions.first?.condition, .bodyEquals(path: "user", expected: "ada"))
    }

    func testPassingAndFailingAsserts() {
        let body = Data(#"{"token":"abc","ok":true,"count":0}"#.utf8)
        let passing = HTTPResponseHandlers.evaluate(
            tests: [
                HTTPResponseTest(
                    label: "ok",
                    assertions: [
                        HTTPResponseAssertion(condition: .statusEquals(200), message: "status", source: "response.status === 200"),
                        HTTPResponseAssertion(condition: .bodyEquals(path: "token", expected: "abc"), message: "token", source: "response.body.token === \"abc\""),
                        HTTPResponseAssertion(condition: .bodyTruthy(path: "ok"), message: nil, source: "response.body.ok"),
                    ]
                ),
            ],
            statusCode: 200,
            data: body
        )
        XCTAssertEqual(passing.notes, ["Passed ok"])
        XCTAssertTrue(passing.errors.isEmpty)

        let failing = HTTPResponseHandlers.evaluate(
            tests: [
                HTTPResponseTest(
                    label: "count",
                    assertions: [
                        HTTPResponseAssertion(condition: .bodyTruthy(path: "count"), message: "count missing", source: "response.body.count"),
                    ]
                ),
            ],
            statusCode: 200,
            data: body
        )
        XCTAssertEqual(failing.errors, ["Failed count: count missing"])
        XCTAssertTrue(failing.notes.isEmpty)
    }
}

final class IDEHTTPSupportPhase3Tests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase3StubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        Phase3StubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        Phase3StubHTTPURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    func testFailedAssertAppearsAsALogError() async throws {
        Phase3StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 500,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":false}"#.utf8))
        }
        let text = """
        GET https://example.com/health

        > {% client.test("healthy", function() { client.assert(response.status === 200, "not healthy"); }); %}
        """
        let support = IDEHTTPSupport()
        support.send(text: text, caretUTF16Offset: 0, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertEqual(support.lastStatusCode, 500)
        XCTAssertTrue(support.responseLog.lines.contains { line in
            if case .error(let text) = line { return text == "Failed healthy: not healthy" }
            return false
        })
    }

    @MainActor
    func testMixedHandlerBindsThenTheNextRequestUsesTheValue() async throws {
        Phase3StubHTTPURLProtocol.handler = { request in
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
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let text = """
        POST https://example.com/login

        > {%
        client.global.set("auth_token", response.body.token);
        client.test("login ok", function() { client.assert(response.status === 200, "status"); });
        %}

        ###
        GET https://example.com/me
        Authorization: Bearer {{auth_token}}

        > {% client.test("me ok", function() { client.assert(response.status === 200, "status"); }); %}
        """
        let support = IDEHTTPSupport()
        support.runAll(text: text, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertEqual(support.globals.snapshot()["auth_token"], "from-login")
        XCTAssertEqual(support.runAllPassed, 2)
        XCTAssertEqual(support.runAllFailed, 0)
        XCTAssertEqual(support.headerMetricText, "2 passed, 0 failed")
        let notes = support.responseLog.lines.compactMap { line -> String? in
            if case .note(let text) = line { return text }
            return nil
        }
        XCTAssertTrue(notes.contains("Passed login ok"))
        XCTAssertTrue(notes.contains("Passed me ok"))
        XCTAssertTrue(notes.contains("Ran 2 requests, 2 passed, 0 failed"))
        XCTAssertFalse(support.responseLog.lines.map(\.text).joined().contains("from-login"))
    }

    @MainActor
    func testRunAllStopsOnTheFirstFailedAssertAndCountsIt() async throws {
        var seen: [String] = []
        Phase3StubHTTPURLProtocol.handler = { request in
            seen.append(request.url?.path ?? "")
            let status = request.url?.path == "/one" ? 200 : 500
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data())
        }
        let text = """
        GET https://example.com/one

        > {% client.test("one", function() { client.assert(response.status === 200, "one"); }); %}

        ###
        GET https://example.com/two

        > {% client.test("two", function() { client.assert(response.status === 200, "two"); }); %}

        ###
        GET https://example.com/three
        """
        let support = IDEHTTPSupport()
        support.runAll(text: text, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertEqual(seen, ["/one", "/two"])
        XCTAssertEqual(support.runAllPassed, 1)
        XCTAssertEqual(support.runAllFailed, 1)
        XCTAssertEqual(support.headerMetricText, "1 passed, 1 failed")
        let notes = support.responseLog.lines.compactMap { line -> String? in
            if case .note(let text) = line { return text }
            return nil
        }
        XCTAssertTrue(notes.contains("Ran 2 requests, 1 passed, 1 failed"))
        XCTAssertTrue(support.responseLog.lines.contains { line in
            if case .error(let text) = line { return text == "Failed two: two" }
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

private final class Phase3StubHTTPURLProtocol: URLProtocol {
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
