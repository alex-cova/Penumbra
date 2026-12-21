import Foundation
import XCTest
@testable import Umbra

final class HTTPCurlExportTests: XCTestCase {
    func testQuotesHeadersBodyAndDigestCredentials() {
        let request = HTTPPreparedRequest(
            method: "POST",
            url: URL(string: "https://example.com/items")!,
            headers: [
                "Content-Type": "application/json",
                "X-Note": "it's fine",
            ],
            body: Data(#"{"ok":true}"#.utf8),
            digest: HTTPDigestLogin(username: "ada", password: "secret")
        )
        let command = HTTPCurlExport.command(for: request)
        XCTAssertTrue(command.hasPrefix("curl -X POST 'https://example.com/items'"))
        XCTAssertTrue(command.contains("-H 'Authorization: Digest ada secret'"))
        XCTAssertTrue(command.contains("-H 'Content-Type: application/json'"))
        XCTAssertTrue(command.contains("-H 'X-Note: it'\\''s fine'"))
        XCTAssertTrue(command.contains("--data-binary '{\"ok\":true}'"))
    }
}

final class HTTPEnvironmentFilesTests: XCTestCase {
    func testPrivateFileOverlaysPublicAndSharedValues() {
        let snapshot = HTTPEnvironmentFiles.merge(
            publicEnvironments: [
                "$shared": ["host": "https://shared.example", "token": "public"],
                "dev": ["host": "https://dev.example"],
                "prod": ["region": "eu"],
            ],
            privateEnvironments: [
                "dev": ["token": "dev-secret"],
            ]
        )
        XCTAssertEqual(snapshot.names, ["dev", "prod"])
        XCTAssertEqual(snapshot.values(for: "dev")["host"], "https://dev.example")
        XCTAssertEqual(snapshot.values(for: "dev")["token"], "dev-secret")
        XCTAssertEqual(snapshot.values(for: "prod")["host"], "https://shared.example")
        XCTAssertEqual(snapshot.values(for: "prod")["token"], "public")
        XCTAssertTrue(snapshot.privateKeys(for: "dev").contains("token"))
        XCTAssertFalse(snapshot.privateKeys(for: "prod").contains("token"))
    }

    func testFileFolderWinsOverTheProjectRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("api", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try #"{"dev":{"host":"https://root.example"}}"#.write(
            to: root.appendingPathComponent(HTTPEnvironmentFiles.publicFileName),
            atomically: true,
            encoding: .utf8
        )
        try #"{"dev":{"host":"https://folder.example"}}"#.write(
            to: folder.appendingPathComponent(HTTPEnvironmentFiles.publicFileName),
            atomically: true,
            encoding: .utf8
        )
        let fileURL = folder.appendingPathComponent("request.http")
        let loaded = HTTPEnvironmentFiles.load(fileURL: fileURL, projectRoot: root)
        XCTAssertEqual(loaded.values(for: "dev")["host"], "https://folder.example")
    }

    func testEnvironmentValuesSubstituteAfterFileVariablesAndBeforeGlobals() throws {
        let text = """
        @host = https://file.example
        GET {{host}}/file
        ###
        GET {{token}}/env
        """
        var globals = ["token": "https://from-global.example", "host": "https://global.example"]
        for (name, value) in ["token": "https://from-env.example", "host": "https://env.example"] {
            globals[name] = value
        }
        let fileRequest = try HTTPRequestParser.parse(text: text, caretUTF16Offset: 0, fileURL: nil, globals: globals)
        XCTAssertEqual(fileRequest.url.absoluteString, "https://file.example/file")
        let envOffset = (text as NSString).range(of: "GET {{token}}").location
        let envRequest = try HTTPRequestParser.parse(
            text: text, caretUTF16Offset: envOffset, fileURL: nil, globals: globals
        )
        XCTAssertEqual(envRequest.url.absoluteString, "https://from-env.example/env")
    }
}

final class HTTPPrettyFormatTests: XCTestCase {
    func testRawFormatLeavesJSONCompact() {
        let response = HTTPURLResponse(
            url: URL(string: "https://example.com")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        let data = Data(#"{"b":2,"a":1}"#.utf8)
        let pretty = HTTPClient.formatResponse(response, data: data, pretty: true)
        let raw = HTTPClient.formatResponse(response, data: data, pretty: false)
        XCTAssertTrue(pretty.contains("\n"))
        XCTAssertTrue(raw.contains(#"{"b":2,"a":1}"#))
        XCTAssertFalse(raw.contains("\n  "))
    }
}

final class IDEHTTPSupportPhase1Tests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase1StubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        Phase1StubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        Phase1StubHTTPURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    func testPrettyToggleRewritesTheLastJSONBody() async throws {
        Phase1StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }
        let support = IDEHTTPSupport()
        support.send(
            text: "GET https://example.com/pretty\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertTrue(support.canTogglePretty)
        XCTAssertTrue(support.showsPrettyBody)
        let pretty = try XCTUnwrap(support.responseLog.lines.compactMap { line -> String? in
            if case .response(let text) = line { return text }
            return nil
        }.last)
        XCTAssertTrue(pretty.contains("\n"))

        support.togglePrettyBody()
        XCTAssertFalse(support.showsPrettyBody)
        let raw = try XCTUnwrap(support.responseLog.lines.compactMap { line -> String? in
            if case .response(let text) = line { return text }
            return nil
        }.last)
        XCTAssertTrue(raw.contains(#"{"ok":true}"#))
    }

    @MainActor
    func testRepeatHeaderShowsAverageLatencyWhenFinished() async throws {
        Phase1StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let support = IDEHTTPSupport()
        support.repeatRequests(
            text: "GET https://example.com/repeat-metric\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            options: HTTPRepeatOptions(count: 2, timeout: 12, waitMilliseconds: 0),
            session: session
        )
        await waitUntilIdle(support)
        let metric = try XCTUnwrap(support.headerMetricText)
        XCTAssertTrue(metric.hasPrefix("avg "))
        XCTAssertTrue(metric.hasSuffix(" ms"))
    }

    @MainActor
    func testSelectedEnvironmentSubstitutesOnSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"dev":{"host":"https://dev.example"},"prod":{"host":"https://prod.example"}}"#.write(
            to: root.appendingPathComponent(HTTPEnvironmentFiles.publicFileName),
            atomically: true,
            encoding: .utf8
        )
        try #"{"dev":{"token":"hidden"}}"#.write(
            to: root.appendingPathComponent(HTTPEnvironmentFiles.privateFileName),
            atomically: true,
            encoding: .utf8
        )

        Phase1StubHTTPURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "prod.example")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data())
        }

        let fileURL = root.appendingPathComponent("request.http")
        let support = IDEHTTPSupport()
        support.setProjectRoot(root)
        support.reloadEnvironments(fileURL: fileURL)
        XCTAssertEqual(support.environmentNames, ["dev", "prod"])
        support.selectEnvironment("prod")
        support.send(
            text: "GET {{host}}/status\n",
            caretUTF16Offset: 0,
            fileURL: fileURL,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertEqual(support.lastStatusCode, 204)
        XCTAssertFalse(support.responseLog.lines.map(\.text).joined().contains("hidden"))
        support.selectEnvironment("dev")
        let items = support.environments.completionItems(fileURL: fileURL)
        XCTAssertEqual(items.first { $0.name == "token" }?.detail, "private")
        XCTAssertEqual(items.first { $0.name == "host" }?.detail, "https://dev.example")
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

private final class Phase1StubHTTPURLProtocol: URLProtocol {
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
