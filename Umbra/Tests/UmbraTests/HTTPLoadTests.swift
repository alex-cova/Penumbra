import AppKit
import Foundation
import XCTest
@testable import Umbra

final class HTTPLoadStatsTests: XCTestCase {
    func testPercentilesAverageAndStatusBuckets() {
        let samples = [
            HTTPLoadSample(elapsed: 0.1, latency: 0.010, statusCode: 200, bytes: 10, error: nil),
            HTTPLoadSample(elapsed: 0.2, latency: 0.020, statusCode: 201, bytes: 20, error: nil),
            HTTPLoadSample(elapsed: 0.3, latency: 0.030, statusCode: 404, bytes: 5, error: nil),
            HTTPLoadSample(elapsed: 0.4, latency: 0.040, statusCode: nil, bytes: 0, error: "timed out"),
        ]
        let summary = HTTPLoadStats.summarize(
            samples: samples, duration: 1, method: "GET", url: "https://example.com/", connections: 2
        )
        XCTAssertEqual(summary.completed, 4)
        XCTAssertEqual(summary.errors, 1)
        XCTAssertEqual(summary.status2xx, 2)
        XCTAssertEqual(summary.status4xx, 1)
        XCTAssertEqual(summary.latencyMin, 0.010, accuracy: 0.000_1)
        XCTAssertEqual(summary.latencyMax, 0.040, accuracy: 0.000_1)
        XCTAssertEqual(summary.latencyAverage, 0.025, accuracy: 0.000_1)
        XCTAssertEqual(summary.latencyP50, 0.020, accuracy: 0.000_1)
        XCTAssertEqual(summary.latencyP90, 0.040, accuracy: 0.000_1)
        XCTAssertEqual(summary.latencyP99, 0.040, accuracy: 0.000_1)
        XCTAssertEqual(summary.requestsPerSecond, 4, accuracy: 0.000_1)
        XCTAssertTrue(summary.text.contains("Reqs/sec:"))
        XCTAssertTrue(summary.text.contains("50%"))
    }

    func testChartBucketsStayBounded() {
        var samples: [HTTPLoadSample] = []
        for index in 0..<2_000 {
            samples.append(
                HTTPLoadSample(
                    elapsed: Double(index) * 0.05,
                    latency: 0.01,
                    statusCode: 200,
                    bytes: 1,
                    error: nil
                )
            )
        }
        let points = HTTPLoadStats.chartPoints(samples)
        XCTAssertLessThanOrEqual(points.count, HTTPLoadLimits.maximumChartPoints)
        XCTAssertGreaterThan(points.count, 1)
        XCTAssertEqual(points.last?.id, Int((1999 * 0.05) / HTTPLoadLimits.chartBucket))
    }

    func testCompactRepeatLine() {
        let ok = HTTPLoadSample(elapsed: 0, latency: 0.042, statusCode: 200, bytes: 1, error: nil)
        XCTAssertEqual(HTTPLoadStats.compactLine(index: 3, sample: ok), "#3  200  42 ms")
        let failed = HTTPLoadSample(elapsed: 0, latency: 0.010, statusCode: nil, bytes: 0, error: "offline")
        XCTAssertEqual(HTTPLoadStats.compactLine(index: 1, sample: failed), "#1  error  10 ms  offline")
    }

    func testOptionsClampToTheCaps() {
        let repeated = HTTPRepeatOptions(count: 0, timeout: 0, waitMilliseconds: -4).clamped()
        XCTAssertEqual(repeated.count, 1)
        XCTAssertEqual(repeated.timeout, 1)
        XCTAssertEqual(repeated.waitMilliseconds, 0)
        let bench = HTTPBenchmarkOptions(connections: 500, duration: 120, requestLimit: -1, timeout: 999).clamped()
        XCTAssertEqual(bench.connections, 50)
        XCTAssertEqual(bench.duration, 60)
        XCTAssertEqual(bench.requestLimit, 0)
        XCTAssertEqual(bench.timeout, 120)
        XCTAssertEqual(bench.warmupSeconds, 0)
        XCTAssertEqual(bench.rampSeconds, 0)
        let warmed = HTTPBenchmarkOptions(
            connections: 4, duration: 5, requestLimit: 3, timeout: 10,
            warmupSeconds: 9, warmupRequests: 8, rampSeconds: 90
        ).clamped()
        XCTAssertEqual(warmed.warmupSeconds, 4)
        XCTAssertEqual(warmed.warmupRequests, 2)
        XCTAssertEqual(warmed.rampSeconds, 60)
    }
}

final class HTTPLoadRunnerTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LoadStubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        LoadStubHTTPURLProtocol.reset()
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        LoadStubHTTPURLProtocol.reset()
        super.tearDown()
    }

    func testRepeatSendsTheChosenCountAndHonorsTimeoutOnTheRequest() async throws {
        LoadStubHTTPURLProtocol.handler = { request in
            XCTAssertEqual(request.timeoutInterval, 12)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/repeat\n", caretUTF16Offset: 0, fileURL: nil
        )
        let result = await HTTPLoadRunner.repeatRequests(
            blueprint: blueprint,
            options: HTTPRepeatOptions(count: 3, timeout: 12, waitMilliseconds: 0),
            globals: [:],
            cookies: nil,
            session: session
        )
        XCTAssertEqual(result.samples.count, 3)
        XCTAssertEqual(result.samples.map(\.statusCode), [200, 200, 200])
        XCTAssertEqual(LoadStubHTTPURLProtocol.requests.count, 3)
        XCTAssertEqual(result.lastResponse?.statusCode, 200)
    }

    func testRepeatWaitsBetweenRequests() async throws {
        LoadStubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/wait\n", caretUTF16Offset: 0, fileURL: nil
        )
        let started = Date()
        let result = await HTTPLoadRunner.repeatRequests(
            blueprint: blueprint,
            options: HTTPRepeatOptions(count: 3, timeout: 12, waitMilliseconds: 80),
            globals: [:],
            cookies: nil,
            session: session
        )
        XCTAssertEqual(result.samples.count, 3)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.15)
    }

    func testRepeatCancelStopsBeforeTheCount() async throws {
        LoadStubHTTPURLProtocol.handler = { request in
            Thread.sleep(forTimeInterval: 0.05)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data())
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/cancel\n", caretUTF16Offset: 0, fileURL: nil
        )
        let session = self.session!
        let task = Task {
            await HTTPLoadRunner.repeatRequests(
                blueprint: blueprint,
                options: HTTPRepeatOptions(count: 40, timeout: 30, waitMilliseconds: 20),
                globals: [:],
                cookies: nil,
                session: session
            )
        }
        try await Task.sleep(for: .milliseconds(80))
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertLessThan(result.samples.count, 40)
        XCTAssertGreaterThan(result.samples.count, 0)
    }

    func testBenchmarkStopsAtTheRequestLimit() async throws {
        LoadStubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/limit\n", caretUTF16Offset: 0, fileURL: nil
        )
        let result = await HTTPLoadRunner.benchmark(
            blueprint: blueprint,
            options: HTTPBenchmarkOptions(connections: 4, duration: 5, requestLimit: 8, timeout: 30),
            globals: [:],
            cookies: nil,
            session: session
        )
        XCTAssertEqual(result.summary.completed, 8)
        XCTAssertEqual(result.summary.status2xx, 8)
        XCTAssertFalse(result.chart.isEmpty)
        XCTAssertLessThanOrEqual(result.chart.count, HTTPLoadLimits.maximumChartPoints)
    }

    func testBenchmarkStopsWhenTheDurationEnds() async throws {
        LoadStubHTTPURLProtocol.handler = { request in
            Thread.sleep(forTimeInterval: 0.05)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data())
        }
        let blueprint = try HTTPRequestParser.makeBlueprint(
            text: "GET https://example.com/duration\n", caretUTF16Offset: 0, fileURL: nil
        )
        let started = Date()
        let result = await HTTPLoadRunner.benchmark(
            blueprint: blueprint,
            options: HTTPBenchmarkOptions(connections: 1, duration: 1, requestLimit: 0, timeout: 30),
            globals: [:],
            cookies: nil,
            session: session
        )
        XCTAssertGreaterThan(result.summary.completed, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertGreaterThanOrEqual(result.summary.duration, 0.9)
    }

    func testBlueprintRefreshKeepsTheRequestAndChangesDynamicVariables() throws {
        let text = """
        POST https://example.com/items?id={{$uuid}}
        Content-Type: application/json

        {"ok":true}
        """
        let blueprint = try HTTPRequestParser.makeBlueprint(text: text, caretUTF16Offset: 0, fileURL: nil)
        let first = try blueprint.prepare()
        let second = try blueprint.prepare()
        XCTAssertEqual(first.method, "POST")
        XCTAssertEqual(second.method, "POST")
        XCTAssertEqual(first.body, second.body)
        XCTAssertEqual(first.url.host, "example.com")
        XCTAssertNotEqual(first.url.query, second.url.query)
        XCTAssertEqual(try HTTPRequestParser.parse(text: text, caretUTF16Offset: 0, fileURL: nil).method, "POST")
    }
}

final class HTTPClientSessionTests: XCTestCase {
    func testConfigurationUsesTimeoutAndConnectionLimit() {
        let configuration = HTTPClient.configuration(
            for: HTTPRequestOptions(),
            cookies: nil,
            timeout: 12,
            maximumConnectionsPerHost: 7
        )
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 12)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 12)
        XCTAssertEqual(configuration.httpMaximumConnectionsPerHost, 7)
    }
}

@MainActor
final class IDEHTTPGutterMenuTests: XCTestCase {
    func testMenuTitlesAndStopEnablement() {
        let idle = IDEHTTPGutterMenu.make(
            canStop: false, send: {}, repeated: {}, benchmark: {}, copyCurl: {}, stop: {}
        )
        XCTAssertEqual(
            IDEHTTPGutterMenu.titles(in: idle),
            ["Send Request", "Repeated Requests…", "Benchmark…", "Copy as cURL", "Stop"]
        )
        XCTAssertEqual(idle.items.last?.isEnabled, false)

        let busy = IDEHTTPGutterMenu.make(
            canStop: true, send: {}, repeated: {}, benchmark: {}, copyCurl: {}, stop: {}
        )
        XCTAssertEqual(busy.items.last?.isEnabled, true)
    }
}

final class IDEHTTPSupportLoadTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LoadStubHTTPURLProtocol.self]
        session = URLSession(configuration: configuration)
        LoadStubHTTPURLProtocol.reset()
        LoadStubHTTPURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]
            )!
            return (response, Data("ok".utf8))
        }
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        LoadStubHTTPURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    func testResendRepeatsTheLastBenchmarkWithTheSameOptions() async throws {
        let support = IDEHTTPSupport()
        let options = HTTPBenchmarkOptions(connections: 2, duration: 5, requestLimit: 4, timeout: 30)
        support.benchmark(
            text: "GET https://example.com/bench\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            options: options,
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertTrue(support.canResend)
        XCTAssertTrue(support.showsBenchmark)
        XCTAssertEqual(support.benchmarkSummary?.completed, 4)
        XCTAssertEqual(LoadStubHTTPURLProtocol.requests.count, 4)
        XCTAssertEqual(support.resendHelp, "Benchmark Again")

        support.resend()
        XCTAssertTrue(support.isSending)
        await waitUntilIdle(support)
        XCTAssertTrue(support.showsBenchmark)
        XCTAssertEqual(support.benchmarkSummary?.completed, 4)
        XCTAssertEqual(LoadStubHTTPURLProtocol.requests.count, 8)
        XCTAssertEqual(support.resendHelp, "Benchmark Again")
    }

    @MainActor
    func testResendRepeatsTheLastRepeatedRequests() async throws {
        let support = IDEHTTPSupport()
        support.repeatRequests(
            text: "GET https://example.com/repeat-again\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            options: HTTPRepeatOptions(count: 3, timeout: 12, waitMilliseconds: 0),
            session: session
        )
        await waitUntilIdle(support)
        XCTAssertTrue(support.canResend)
        XCTAssertFalse(support.showsBenchmark)
        XCTAssertEqual(LoadStubHTTPURLProtocol.requests.count, 3)
        XCTAssertEqual(support.resendHelp, "Repeat Requests Again")

        support.resend()
        await waitUntilIdle(support)
        XCTAssertEqual(LoadStubHTTPURLProtocol.requests.count, 6)
        XCTAssertEqual(support.resendHelp, "Repeat Requests Again")
    }

    @MainActor
    func testBenchmarkHeaderShowsRequestsPerSecondInsteadOfTotalDuration() async throws {
        let support = IDEHTTPSupport()
        support.benchmark(
            text: "GET https://example.com/rate\n",
            caretUTF16Offset: 0,
            fileURL: nil,
            options: HTTPBenchmarkOptions(connections: 2, duration: 5, requestLimit: 4, timeout: 30),
            session: session
        )
        XCTAssertEqual(support.headerMetricText, "0.0 req/s")
        await waitUntilIdle(support)
        let duration = try XCTUnwrap(support.lastDuration)
        XCTAssertGreaterThan(duration, 0)
        XCTAssertEqual(
            support.headerMetricText,
            String(format: "%.1f req/s", support.benchmarkRequestsPerSecond)
        )
        XCTAssertFalse(support.headerMetricText?.contains("ms") ?? true)
        XCTAssertEqual(support.benchmarkRequestsPerSecond, support.benchmarkSummary?.requestsPerSecond)
    }

    @MainActor
    private func waitUntilIdle(_ support: IDEHTTPSupport, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while support.isSending, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(support.isSending, "HTTP load run did not finish")
    }
}

private final class LoadStubHTTPURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        handler = nil
        requests = []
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

final class HTTPLoadFormTests: XCTestCase {
    func testUnitChangesPreserveEverySupportedDuration() {
        var form = IDEHTTPBenchmarkForm()
        XCTAssertEqual(form.options, .default)
        for seconds in HTTPLoadLimits.durationSeconds {
            form.setSeconds(seconds)
            form.useMinutes(true)
            XCTAssertEqual(form.seconds, seconds)
            form.useMinutes(false)
            XCTAssertEqual(form.duration, String(seconds))
        }
    }

    func testPresetRoundTrip() throws {
        var form = IDEHTTPBenchmarkForm()
        form.minutes = true
        form.duration = "0,5"
        form.connections = "3"
        form.ramp = "2"
        let data = try JSONEncoder().encode(["Test": form])
        let saved = try JSONDecoder().decode([String: IDEHTTPBenchmarkForm].self, from: data)
        XCTAssertEqual(saved["Test"], form)
        XCTAssertEqual(saved["Test"]?.options?.duration, 30)
    }

    func testInvalidInputBlocksRun() {
        var form = IDEHTTPBenchmarkForm()
        for value in ["", "NaN", "61", "0", "-1"] {
            form.duration = value
            XCTAssertNil(form.options)
        }
        form.duration = "10"
        form.warmup = "10"
        XCTAssertNil(form.options)
        form.warmup = "9"
        form.limit = "5"
        form.requests = "5"
        XCTAssertNil(form.options)
        form.requests = "4"
        XCTAssertNotNil(form.options)
    }
}
