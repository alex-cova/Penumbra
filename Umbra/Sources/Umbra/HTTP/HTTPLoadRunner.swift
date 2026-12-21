import Foundation

/// Sequential repeats and a concurrent benchmark of one `.http` request. Templates are expanded
/// again on every send. `>>` writes, auto-saved bodies, `client.global.set` and assertions stay on the
/// single-send path.
enum HTTPLoadRunner {
    struct RepeatResult: Sendable {
        var samples: [HTTPLoadSample]
        var lastPrepared: HTTPPreparedRequest?
        var lastResponse: HTTPURLResponse?
        var lastData: Data?
        var cancelled: Bool
    }

    struct BenchmarkResult: Sendable {
        var summary: HTTPLoadSummary
        var chart: [HTTPLoadChartPoint]
        var samples: [HTTPLoadSample]
        var cancelled: Bool
    }

    static func repeatRequests(
        blueprint: HTTPRequestBlueprint,
        options: HTTPRepeatOptions,
        globals: [String: String],
        namedResponses: [String: HTTPNamedResponse] = [:],
        cookies: HTTPCookieJar?,
        session: URLSession? = nil,
        onSample: (@Sendable (Int, HTTPLoadSample) -> Void)? = nil
    ) async -> RepeatResult {
        let options = options.clamped()
        let ownsSession = session == nil
        let active = session ?? HTTPClient.makeSession(
            options: blueprint.options,
            cookies: cookies,
            timeout: options.timeout
        )
        defer {
            if ownsSession {
                active.finishTasksAndInvalidate()
            }
        }

        var samples: [HTTPLoadSample] = []
        var lastPrepared: HTTPPreparedRequest?
        var lastResponse: HTTPURLResponse?
        var lastData: Data?
        let started = Date()

        for index in 1...options.count {
            if Task.isCancelled { break }
            let sampleStarted = Date()
            var prepared: HTTPPreparedRequest?
            do {
                let request = try blueprint.prepare(globals: globals, namedResponses: namedResponses)
                prepared = request
                lastPrepared = request
                let (response, data) = try await HTTPClient.send(
                    request,
                    session: active,
                    cookies: cookies,
                    timeout: options.timeout
                )
                lastResponse = response
                lastData = data
                let sample = HTTPLoadSample(
                    elapsed: Date().timeIntervalSince(started),
                    latency: Date().timeIntervalSince(sampleStarted),
                    statusCode: response.statusCode,
                    bytes: data.count,
                    error: nil
                )
                samples.append(sample)
                onSample?(index, sample)
            } catch {
                let sample = HTTPLoadSample(
                    elapsed: Date().timeIntervalSince(started),
                    latency: Date().timeIntervalSince(sampleStarted),
                    statusCode: nil,
                    bytes: 0,
                    error: error.localizedDescription
                )
                samples.append(sample)
                onSample?(index, sample)
                lastPrepared = prepared ?? lastPrepared
            }
            if index < options.count, options.waitMilliseconds > 0, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(options.waitMilliseconds))
            }
        }

        return RepeatResult(
            samples: samples,
            lastPrepared: lastPrepared,
            lastResponse: lastResponse,
            lastData: lastData,
            cancelled: Task.isCancelled
        )
    }

    static func benchmark(
        blueprint: HTTPRequestBlueprint,
        options: HTTPBenchmarkOptions,
        globals: [String: String],
        namedResponses: [String: HTTPNamedResponse] = [:],
        cookies: HTTPCookieJar?,
        session: URLSession? = nil,
        onProgress: (@Sendable (HTTPLoadProgress) -> Void)? = nil
    ) async -> BenchmarkResult {
        let options = options.clamped()
        let ownsSession = session == nil
        let active = session ?? HTTPClient.makeSession(
            options: blueprint.options,
            cookies: cookies,
            timeout: options.timeout,
            maximumConnectionsPerHost: options.connections
        )
        defer {
            if ownsSession {
                active.finishTasksAndInvalidate()
            }
        }

        let started = Date()
        let collector = HTTPLoadCollector(
            requestLimit: options.requestLimit == 0 ? nil : options.requestLimit,
            deadline: started.addingTimeInterval(options.duration),
            connections: options.connections,
            rampSeconds: options.rampSeconds,
            warmupSeconds: options.warmupSeconds,
            warmupRequests: options.warmupRequests,
            started: started,
            onProgress: onProgress
        )
        let method: String
        let url: String
        if let preview = try? blueprint.prepare(globals: globals, namedResponses: namedResponses) {
            method = preview.method
            url = preview.url.absoluteString
        } else {
            method = blueprint.method
            url = blueprint.targetText
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<options.connections {
                group.addTask {
                    await worker(
                        blueprint: blueprint,
                        timeout: options.timeout,
                        globals: globals,
                        namedResponses: namedResponses,
                        cookies: cookies,
                        session: active,
                        collector: collector,
                        started: started
                    )
                }
            }
        }

        let samples = HTTPLoadStats.measuredSamples(
            await collector.snapshot(),
            warmupSeconds: options.warmupSeconds,
            warmupRequests: options.warmupRequests
        )
        let wall = Date().timeIntervalSince(started)
        let duration = options.warmupSeconds > 0
            ? max(wall - TimeInterval(options.warmupSeconds), 0.000_001)
            : wall
        let summary = HTTPLoadStats.summarize(
            samples: samples,
            duration: duration,
            method: method,
            url: url,
            connections: options.connections
        )
        return BenchmarkResult(
            summary: summary,
            chart: HTTPLoadStats.chartPoints(samples),
            samples: samples,
            cancelled: Task.isCancelled
        )
    }

    private static func worker(
        blueprint: HTTPRequestBlueprint,
        timeout: TimeInterval,
        globals: [String: String],
        namedResponses: [String: HTTPNamedResponse],
        cookies: HTTPCookieJar?,
        session: URLSession,
        collector: HTTPLoadCollector,
        started: Date
    ) async {
        while !Task.isCancelled {
            guard await collector.acquire() else { return }
            let sampleStarted = Date()
            do {
                let request = try blueprint.prepare(globals: globals, namedResponses: namedResponses)
                let (response, data) = try await HTTPClient.send(
                    request,
                    session: session,
                    cookies: cookies,
                    timeout: timeout
                )
                await collector.record(
                    HTTPLoadSample(
                        elapsed: Date().timeIntervalSince(started),
                        latency: Date().timeIntervalSince(sampleStarted),
                        statusCode: response.statusCode,
                        bytes: data.count,
                        error: nil
                    )
                )
            } catch {
                await collector.record(
                    HTTPLoadSample(
                        elapsed: Date().timeIntervalSince(started),
                        latency: Date().timeIntervalSince(sampleStarted),
                        statusCode: nil,
                        bytes: 0,
                        error: error.localizedDescription
                    )
                )
            }
        }
    }
}

private actor HTTPLoadCollector {
    private var samples: [HTTPLoadSample] = []
    private var startedCount = 0
    private var inFlight = 0
    private let requestLimit: Int?
    private let deadline: Date
    private let connections: Int
    private let rampSeconds: Int
    private let warmupSeconds: Int
    private let warmupRequests: Int
    private let started: Date
    private let onProgress: (@Sendable (HTTPLoadProgress) -> Void)?
    private var lastPublish = Date.distantPast
    /// Peak connections in flight, for tests of the ramp cap.
    private(set) var peakConnections = 0

    init(
        requestLimit: Int?,
        deadline: Date,
        connections: Int,
        rampSeconds: Int,
        warmupSeconds: Int,
        warmupRequests: Int,
        started: Date,
        onProgress: (@Sendable (HTTPLoadProgress) -> Void)?
    ) {
        self.requestLimit = requestLimit
        self.deadline = deadline
        self.connections = connections
        self.rampSeconds = rampSeconds
        self.warmupSeconds = warmupSeconds
        self.warmupRequests = warmupRequests
        self.started = started
        self.onProgress = onProgress
    }

    func acquire() async -> Bool {
        while !Task.isCancelled {
            if Date() >= deadline { return false }
            if let requestLimit, startedCount >= requestLimit { return false }
            let allowed = HTTPLoadStats.allowedConnections(
                elapsed: Date().timeIntervalSince(started),
                cap: connections,
                rampSeconds: rampSeconds
            )
            if inFlight < allowed {
                inFlight += 1
                startedCount += 1
                peakConnections = max(peakConnections, inFlight)
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func record(_ sample: HTTPLoadSample) {
        inFlight = max(0, inFlight - 1)
        samples.append(sample)
        publishIfNeeded()
    }

    func snapshot() -> [HTTPLoadSample] {
        samples
    }

    private func publishIfNeeded() {
        guard let onProgress else { return }
        let measured = HTTPLoadStats.measuredSamples(
            samples,
            warmupSeconds: warmupSeconds,
            warmupRequests: warmupRequests
        )
        guard !measured.isEmpty else { return }
        let now = Date()
        guard now.timeIntervalSince(lastPublish) >= HTTPLoadLimits.chartBucket || measured.count == 1 else { return }
        lastPublish = now
        let elapsed = max(measured.last?.elapsed ?? 0, 0.000_001)
        onProgress(
            HTTPLoadProgress(
                completed: measured.count,
                errors: measured.filter { $0.error != nil }.count,
                requestsPerSecond: Double(measured.count) / elapsed,
                chart: HTTPLoadStats.chartPoints(measured)
            )
        )
    }
}
