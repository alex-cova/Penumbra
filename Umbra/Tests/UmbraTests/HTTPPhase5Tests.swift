import Foundation
import XCTest
@testable import Umbra

final class HTTPLoadWarmupRampTests: XCTestCase {
    func testWarmupSamplesAreExcluded() {
        let samples = (0..<6).map { index in
            HTTPLoadSample(
                elapsed: Double(index) * 0.5,
                latency: 0.01 * Double(index + 1),
                statusCode: 200,
                bytes: 1,
                error: nil
            )
        }
        let measured = HTTPLoadStats.measuredSamples(samples, warmupSeconds: 1, warmupRequests: 2)
        XCTAssertEqual(measured.count, 4)
        XCTAssertEqual(measured.first?.elapsed, 1.0)
        XCTAssertEqual(measured.map(\.latency), [0.03, 0.04, 0.05, 0.06])
    }

    func testRampNeverExceedsTheCap() {
        for step in 0...20 {
            let allowed = HTTPLoadStats.allowedConnections(
                elapsed: Double(step) * 0.5,
                cap: 4,
                rampSeconds: 1
            )
            XCTAssertLessThanOrEqual(allowed, 4)
            XCTAssertGreaterThanOrEqual(allowed, 1)
        }
        XCTAssertEqual(HTTPLoadStats.allowedConnections(elapsed: 0, cap: 4, rampSeconds: 1), 1)
        XCTAssertEqual(HTTPLoadStats.allowedConnections(elapsed: 1.0, cap: 4, rampSeconds: 1), 2)
        XCTAssertEqual(HTTPLoadStats.allowedConnections(elapsed: 10, cap: 4, rampSeconds: 1), 4)
        XCTAssertEqual(HTTPLoadStats.allowedConnections(elapsed: 0, cap: 4, rampSeconds: 0), 4)
    }

    func testOverlayKeepsBothSeries() {
        let previous = [
            HTTPLoadChartPoint(id: 0, elapsed: 0.2, latencyMs: 10, requestsPerSecond: 5),
            HTTPLoadChartPoint(id: 1, elapsed: 0.4, latencyMs: 12, requestsPerSecond: 6),
        ]
        let current = [
            HTTPLoadChartPoint(id: 0, elapsed: 0.2, latencyMs: 8, requestsPerSecond: 7),
            HTTPLoadChartPoint(id: 1, elapsed: 0.4, latencyMs: 9, requestsPerSecond: 8),
        ]
        let overlay = HTTPLoadStats.overlay(current: current, previous: previous)
        XCTAssertEqual(overlay.current, current)
        XCTAssertEqual(overlay.previous, previous)
        XCTAssertEqual(overlay.current.count + overlay.previous.count, 4)
    }

    func testExportRoundTrip() throws {
        let samples = [
            HTTPLoadSample(elapsed: 0.1, latency: 0.02, statusCode: 200, bytes: 12, error: nil),
            HTTPLoadSample(elapsed: 0.3, latency: 0.04, statusCode: nil, bytes: 0, error: "timed out, retry"),
        ]
        let json = try HTTPLoadExport.json(samples)
        XCTAssertEqual(try HTTPLoadExport.samples(fromJSON: json), samples)
        let csv = HTTPLoadExport.csv(samples)
        XCTAssertEqual(HTTPLoadExport.samples(fromCSV: csv), samples)
        let summary = HTTPLoadStats.summarize(
            samples: samples, duration: 1, method: "GET", url: "https://example.com/", connections: 2
        )
        let markdown = HTTPLoadExport.markdown(summary)
        XCTAssertTrue(markdown.contains("# Benchmark GET https://example.com/"))
        XCTAssertTrue(markdown.contains("| Reqs/sec |"))
        let beside = HTTPLoadExport.fileURL(
            beside: URL(fileURLWithPath: "/tmp/api.http"),
            extension: "json"
        )
        XCTAssertEqual(beside.lastPathComponent, "api.benchmark.json")
    }
}

final class HTTPLoadRunnerPhase5Tests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase5StubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        Phase5StubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        Phase5StubHTTPURLProtocol.reset()
        super.tearDown()
    }

    func testWarmupRequestsAreLeftOutOfTheSummary() async throws {
        Phase5StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/warmup\n", caretUTF16Offset: 0, fileURL: nil
        )
        let result = await HTTPLoadRunner.benchmark(
            blueprint: blueprint,
            options: HTTPBenchmarkOptions(
                connections: 1, duration: 5, requestLimit: 8, timeout: 30, warmupRequests: 3
            ),
            globals: [:],
            cookies: nil,
            session: session
        )
        XCTAssertEqual(Phase5StubHTTPURLProtocol.requests.count, 8)
        XCTAssertEqual(result.summary.completed, 5)
        XCTAssertEqual(result.samples.count, 5)
    }

    func testRampKeepsConcurrencyAtOrBelowTheCap() async throws {
        Phase5StubHTTPURLProtocol.handler = { request in
            Phase5StubHTTPURLProtocol.enter()
            Thread.sleep(forTimeInterval: 0.04)
            Phase5StubHTTPURLProtocol.leave()
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data())
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/ramp\n", caretUTF16Offset: 0, fileURL: nil
        )
        let result = await HTTPLoadRunner.benchmark(
            blueprint: blueprint,
            options: HTTPBenchmarkOptions(
                connections: 3, duration: 2, requestLimit: 0, timeout: 30, rampSeconds: 1
            ),
            globals: [:],
            cookies: nil,
            session: session
        )
        XCTAssertGreaterThan(result.summary.completed, 0)
        XCTAssertLessThanOrEqual(Phase5StubHTTPURLProtocol.peakConnections, 3)
        XCTAssertGreaterThanOrEqual(Phase5StubHTTPURLProtocol.peakConnections, 1)
    }
}

final class IDEHTTPSupportPhase5Tests: XCTestCase {
    @MainActor
    func testSecondBenchmarkKeepsThePreviousChart() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Phase5StubHTTPURLProtocol.self]
        let session = URLSession(configuration: configuration)
        Phase5StubHTTPURLProtocol.reset()
        Phase5StubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let support = IDEHTTPSupport()
        let options = HTTPBenchmarkOptions(connections: 2, duration: 5, requestLimit: 4, timeout: 30)
        support.benchmark(
            text: "GET https://example.com/overlay\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            options: options,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertFalse(support.benchmarkChart.isEmpty)
        XCTAssertTrue(support.previousBenchmarkChart.isEmpty)

        support.benchmark(
            text: "GET https://example.com/overlay\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            options: options,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertFalse(support.benchmarkChart.isEmpty)
        XCTAssertFalse(support.previousBenchmarkChart.isEmpty)
        XCTAssertNotNil(support.previousBenchmarkSummary)
        let overlay = HTTPLoadStats.overlay(
            current: support.benchmarkChart,
            previous: support.previousBenchmarkChart
        )
        XCTAssertEqual(overlay.current, support.benchmarkChart)
        XCTAssertEqual(overlay.previous, support.previousBenchmarkChart)
        session.invalidateAndCancel()
        Phase5StubHTTPURLProtocol.reset()
    }

    @MainActor
    private func waitUntilIdle(_ support: IDEHTTPSupport, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while support.isSending, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(support.isSending, "HTTP benchmark did not finish")
    }
}

private final class Phase5StubHTTPURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var inFlight = 0
    nonisolated(unsafe) static var peakConnections = 0
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        handler = nil
        requests = []
        inFlight = 0
        peakConnections = 0
        lock.unlock()
    }

    static func enter() {
        lock.lock()
        inFlight += 1
        peakConnections = max(peakConnections, inFlight)
        lock.unlock()
    }

    static func leave() {
        lock.lock()
        inFlight = max(0, inFlight - 1)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.requests.append(request)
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
