import Foundation
import XCTest
@testable import Umbra

final class HTTPJSONInspectTests: XCTestCase {
    func testPathAtAClickOffset() {
        let json = """
        {
          "user": {
            "id": 7,
            "name": "ada"
          },
          "items": [true, null]
        }
        """
        let idOffset = (json as NSString).range(of: "7").location
        XCTAssertEqual(HTTPJSONInspect.hit(in: json, utf16Offset: idOffset), HTTPJSONHit(path: "$.user.id", value: "7"))

        let nameOffset = (json as NSString).range(of: "ada").location
        XCTAssertEqual(
            HTTPJSONInspect.hit(in: json, utf16Offset: nameOffset),
            HTTPJSONHit(path: "$.user.name", value: "ada")
        )

        let keyOffset = (json as NSString).range(of: "\"name\"").location
        XCTAssertEqual(
            HTTPJSONInspect.hit(in: json, utf16Offset: keyOffset),
            HTTPJSONHit(path: "$.user.name", value: "name")
        )

        let itemOffset = (json as NSString).range(of: "true").location
        XCTAssertEqual(
            HTTPJSONInspect.hit(in: json, utf16Offset: itemOffset),
            HTTPJSONHit(path: "$.items[0]", value: "true")
        )
    }

    func testClickInTheLogMapsOntoTheLastJSONBody() {
        let body = #"{"user":{"id":7}}"#
        let response = "HTTP/1.1 200 OK\nContent-Type: application/json\n\n\(body)"
        let lines: [HTTPResponseLog.Line] = [
            .request("GET https://example.com/me"),
            .response(response),
        ]
        let log = lines.map(\.text).joined(separator: "\n")
        let offset = (log as NSString).range(of: "7").location
        XCTAssertEqual(
            HTTPJSONInspect.hit(inLog: lines, utf16Offset: offset),
            HTTPJSONHit(path: "$.user.id", value: "7")
        )
        XCTAssertNil(HTTPJSONInspect.hit(inLog: lines, utf16Offset: 0))
    }

    func testQuotedKeysUseBracketPaths() {
        let json = #"{"content-type":"json"}"#
        let offset = (json as NSString).range(of: "json").location
        XCTAssertEqual(
            HTTPJSONInspect.hit(in: json, utf16Offset: offset),
            HTTPJSONHit(path: #"$["content-type"]"#, value: "json")
        )
    }
}

final class IDEHTTPSupportPhase4Tests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase4StubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        Phase4StubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        Phase4StubHTTPURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    func testHistoryPairSelectsPreviousAndCurrentBodies() async throws {
        Phase4StubHTTPURLProtocol.handler = { request in
            let body = request.url?.path == "/one" ? #"{"n":1}"# : #"{"n":2}"#
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        let support = IDEHTTPSupport()
        support.send(text: "GET https://example.com/one\n", caretUTF16Offset: 0, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertFalse(support.canCompareWithPrevious)
        XCTAssertNil(support.comparePair())

        support.send(text: "GET https://example.com/two\n", caretUTF16Offset: 0, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertTrue(support.canCompareWithPrevious)
        let pair = try XCTUnwrap(support.comparePair())
        XCTAssertTrue(pair.previous.contains("\"n\""))
        XCTAssertTrue(pair.previous.contains("1"))
        XCTAssertTrue(pair.current.contains("2"))

        let first = try XCTUnwrap(support.sendHistory.first)
        support.restoreHistory(first.id)
        XCTAssertFalse(support.canCompareWithPrevious)
        XCTAssertNil(support.comparePair())

        let second = try XCTUnwrap(support.sendHistory.last)
        support.restoreHistory(second.id)
        XCTAssertTrue(support.canCompareWithPrevious)
        XCTAssertTrue(try XCTUnwrap(support.comparePair()).current.contains("2"))
    }

    @MainActor
    func testMissingPreviousResponseDisablesCompare() async throws {
        Phase4StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let support = IDEHTTPSupport()
        XCTAssertFalse(support.canCompareWithPrevious)
        support.send(text: "GET https://example.com/only\n", caretUTF16Offset: 0, fileURL: nil, session: session)
        await waitUntilIdle(support)
        XCTAssertEqual(support.sendHistory.count, 1)
        XCTAssertFalse(support.canCompareWithPrevious)
        XCTAssertNil(support.comparePair())
        XCTAssertFalse(support.canCompareWithSavedFile)
    }

    @MainActor
    func testSavedFileCompareUsesTheWrittenBody() async throws {
        Phase4StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"saved":true}"#.utf8))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileURL = folder.appendingPathComponent("request.http")
        try "GET https://example.com/save\n\n>>! saved.json\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let support = IDEHTTPSupport()
        support.send(
            text: "GET https://example.com/save\n\n>>! saved.json\n",
            caretUTF16Offset: 0,
            fileURL: fileURL,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertTrue(support.canCompareWithSavedFile)
        let pair = try XCTUnwrap(support.savedFileComparePair())
        XCTAssertEqual(pair.previousTitle, "saved.json")
        XCTAssertTrue(pair.previous.contains("saved"))
        XCTAssertTrue(pair.current.contains("saved"))
        XCTAssertEqual(support.lastSavedFile?.lastPathComponent, "saved.json")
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

private final class Phase4StubHTTPURLProtocol: URLProtocol {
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
