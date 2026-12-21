import Foundation

enum HTTPLoadLimits {
    static let repeatCount = 1...1_000
    static let timeoutSeconds = 1...120
    static let waitMilliseconds = 0...60_000
    static let connections = 1...50
    static let durationSeconds = 1...60
    static let requestLimit = 0...100_000
    static let warmupSeconds = 0...59
    static let warmupRequests = 0...100_000
    static let rampSeconds = 0...60
    static let chartBucket: TimeInterval = 0.2
    static let maximumChartPoints = 400

    static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

struct HTTPRepeatOptions: Equatable, Sendable {
    var count: Int
    var timeout: TimeInterval
    var waitMilliseconds: Int

    static let `default` = HTTPRepeatOptions(count: 10, timeout: 30, waitMilliseconds: 0)

    func clamped() -> HTTPRepeatOptions {
        HTTPRepeatOptions(
            count: HTTPLoadLimits.clamp(count, to: HTTPLoadLimits.repeatCount),
            timeout: TimeInterval(HTTPLoadLimits.clamp(Int(timeout.rounded()), to: HTTPLoadLimits.timeoutSeconds)),
            waitMilliseconds: HTTPLoadLimits.clamp(waitMilliseconds, to: HTTPLoadLimits.waitMilliseconds)
        )
    }
}

struct HTTPBenchmarkOptions: Equatable, Sendable {
    var connections: Int
    var duration: TimeInterval
    /// 0 means run until `duration`.
    var requestLimit: Int
    var timeout: TimeInterval
    /// Seconds at the start whose samples are left out of the summary. 0 keeps every sample.
    var warmupSeconds: Int
    /// Leading samples left out of the summary. 0 keeps every sample.
    var warmupRequests: Int
    /// Seconds between adding one connection, starting at 1. 0 starts at `connections`.
    var rampSeconds: Int

    static let `default` = HTTPBenchmarkOptions(connections: 10, duration: 10, requestLimit: 0, timeout: 30)

    init(
        connections: Int,
        duration: TimeInterval,
        requestLimit: Int,
        timeout: TimeInterval,
        warmupSeconds: Int = 0,
        warmupRequests: Int = 0,
        rampSeconds: Int = 0
    ) {
        self.connections = connections
        self.duration = duration
        self.requestLimit = requestLimit
        self.timeout = timeout
        self.warmupSeconds = warmupSeconds
        self.warmupRequests = warmupRequests
        self.rampSeconds = rampSeconds
    }

    func clamped() -> HTTPBenchmarkOptions {
        let duration = TimeInterval(HTTPLoadLimits.clamp(Int(duration.rounded()), to: HTTPLoadLimits.durationSeconds))
        let requestLimit = HTTPLoadLimits.clamp(requestLimit, to: HTTPLoadLimits.requestLimit)
        var warmupRequests = HTTPLoadLimits.clamp(warmupRequests, to: HTTPLoadLimits.warmupRequests)
        if requestLimit > 0 {
            warmupRequests = min(warmupRequests, max(0, requestLimit - 1))
        }
        return HTTPBenchmarkOptions(
            connections: HTTPLoadLimits.clamp(connections, to: HTTPLoadLimits.connections),
            duration: duration,
            requestLimit: requestLimit,
            timeout: TimeInterval(HTTPLoadLimits.clamp(Int(timeout.rounded()), to: HTTPLoadLimits.timeoutSeconds)),
            warmupSeconds: min(
                HTTPLoadLimits.clamp(warmupSeconds, to: HTTPLoadLimits.warmupSeconds),
                max(0, Int(duration) - 1)
            ),
            warmupRequests: warmupRequests,
            rampSeconds: HTTPLoadLimits.clamp(rampSeconds, to: HTTPLoadLimits.rampSeconds)
        )
    }
}

struct HTTPLoadSample: Equatable, Sendable, Codable {
    var elapsed: TimeInterval
    var latency: TimeInterval
    var statusCode: Int?
    var bytes: Int
    var error: String?
}

struct HTTPLoadChartPoint: Identifiable, Equatable, Sendable {
    var id: Int
    var elapsed: TimeInterval
    var latencyMs: Double
    var requestsPerSecond: Double
}

struct HTTPLoadSummary: Equatable, Sendable {
    var method: String
    var url: String
    var connections: Int
    var duration: TimeInterval
    var completed: Int
    var errors: Int
    var requestsPerSecond: Double
    var latencyAverage: TimeInterval
    var latencyStdev: TimeInterval
    var latencyMin: TimeInterval
    var latencyMax: TimeInterval
    var latencyP50: TimeInterval
    var latencyP90: TimeInterval
    var latencyP99: TimeInterval
    var status1xx: Int
    var status2xx: Int
    var status3xx: Int
    var status4xx: Int
    var status5xx: Int
    var statusOther: Int
    var bytes: Int
    var throughputBytesPerSecond: Double
    var errorCounts: [String: Int]

    var text: String {
        var lines = [
            "Benchmark \(method) \(url)",
            "Connections: \(connections)  Duration: \(String(format: "%.1f", duration)) s  Requests: \(completed)",
            String(format: "Reqs/sec: %.2f", requestsPerSecond),
            String(
                format: "Latency: avg %.2f ms  stdev %.2f ms  min %.2f ms  max %.2f ms",
                latencyAverage * 1000, latencyStdev * 1000, latencyMin * 1000, latencyMax * 1000
            ),
            String(format: "  50%% %.2f ms", latencyP50 * 1000),
            String(format: "  90%% %.2f ms", latencyP90 * 1000),
            String(format: "  99%% %.2f ms", latencyP99 * 1000),
            "HTTP: 1xx \(status1xx), 2xx \(status2xx), 3xx \(status3xx), 4xx \(status4xx), 5xx \(status5xx), other \(statusOther)",
            "Errors: \(errors)",
        ]
        if !errorCounts.isEmpty {
            for (message, count) in errorCounts.sorted(by: { $0.key < $1.key }) {
                lines.append("  \(message) — \(count)")
            }
        }
        lines.append(String(format: "Throughput: %.2f MB/s", throughputBytesPerSecond / 1_048_576))
        return lines.joined(separator: "\n")
    }
}

struct HTTPLoadProgress: Equatable, Sendable {
    var completed: Int
    var errors: Int
    var requestsPerSecond: Double
    var chart: [HTTPLoadChartPoint]
}

enum HTTPLoadStats {
    static func summarize(
        samples: [HTTPLoadSample],
        duration: TimeInterval,
        method: String,
        url: String,
        connections: Int
    ) -> HTTPLoadSummary {
        let latencies = samples.map(\.latency).sorted()
        let completed = samples.count
        let errors = samples.filter { $0.error != nil }.count
        let bytes = samples.reduce(0) { $0 + $1.bytes }
        let elapsed = max(duration, 0.000_001)
        var status1xx = 0, status2xx = 0, status3xx = 0, status4xx = 0, status5xx = 0, statusOther = 0
        var errorCounts: [String: Int] = [:]
        for sample in samples {
            if let error = sample.error {
                errorCounts[error, default: 0] += 1
            }
            if let code = sample.statusCode {
                switch code {
                case 100..<200: status1xx += 1
                case 200..<300: status2xx += 1
                case 300..<400: status3xx += 1
                case 400..<500: status4xx += 1
                case 500..<600: status5xx += 1
                default: statusOther += 1
                }
            }
        }
        return HTTPLoadSummary(
            method: method,
            url: url,
            connections: connections,
            duration: duration,
            completed: completed,
            errors: errors,
            requestsPerSecond: Double(completed) / elapsed,
            latencyAverage: average(latencies),
            latencyStdev: stdev(latencies),
            latencyMin: latencies.first ?? 0,
            latencyMax: latencies.last ?? 0,
            latencyP50: percentile(latencies, 0.50),
            latencyP90: percentile(latencies, 0.90),
            latencyP99: percentile(latencies, 0.99),
            status1xx: status1xx,
            status2xx: status2xx,
            status3xx: status3xx,
            status4xx: status4xx,
            status5xx: status5xx,
            statusOther: statusOther,
            bytes: bytes,
            throughputBytesPerSecond: Double(bytes) / elapsed,
            errorCounts: errorCounts
        )
    }

    /// Samples that count toward the summary. Warm-up seconds and the first warm-up requests are dropped.
    static func measuredSamples(
        _ samples: [HTTPLoadSample],
        warmupSeconds: Int,
        warmupRequests: Int
    ) -> [HTTPLoadSample] {
        samples.enumerated().compactMap { index, sample in
            if warmupRequests > 0, index < warmupRequests { return nil }
            if warmupSeconds > 0, sample.elapsed < TimeInterval(warmupSeconds) { return nil }
            return sample
        }
    }

    /// Connections allowed at `elapsed`. A ramp starts at 1 and adds one every `rampSeconds`.
    static func allowedConnections(elapsed: TimeInterval, cap: Int, rampSeconds: Int) -> Int {
        let cap = max(cap, 1)
        guard rampSeconds > 0 else { return cap }
        let added = Int(max(elapsed, 0) / TimeInterval(rampSeconds))
        return min(cap, 1 + added)
    }

    /// Previous and current chart series, kept separate so a later run can overlay the last one.
    static func overlay(
        current: [HTTPLoadChartPoint],
        previous: [HTTPLoadChartPoint]
    ) -> (current: [HTTPLoadChartPoint], previous: [HTTPLoadChartPoint]) {
        (current, previous)
    }

    static func chartPoints(
        _ samples: [HTTPLoadSample],
        bucket: TimeInterval = HTTPLoadLimits.chartBucket,
        maximumPoints: Int = HTTPLoadLimits.maximumChartPoints
    ) -> [HTTPLoadChartPoint] {
        guard bucket > 0, !samples.isEmpty else { return [] }
        var buckets: [Int: (latencySum: TimeInterval, count: Int, lastElapsed: TimeInterval)] = [:]
        for sample in samples {
            let index = Int(sample.elapsed / bucket)
            var entry = buckets[index] ?? (0, 0, sample.elapsed)
            entry.latencySum += sample.latency
            entry.count += 1
            entry.lastElapsed = sample.elapsed
            buckets[index] = entry
        }
        var points = buckets.keys.sorted().map { index -> HTTPLoadChartPoint in
            let entry = buckets[index]!
            return HTTPLoadChartPoint(
                id: index,
                elapsed: entry.lastElapsed,
                latencyMs: (entry.latencySum / Double(entry.count)) * 1000,
                requestsPerSecond: Double(entry.count) / bucket
            )
        }
        if points.count > maximumPoints {
            points = Array(points.suffix(maximumPoints))
        }
        return points
    }

    static func compactLine(index: Int, sample: HTTPLoadSample) -> String {
        let latency = String(format: "%.0f ms", sample.latency * 1000)
        if let error = sample.error {
            return "#\(index)  error  \(latency)  \(error)"
        }
        let status = sample.statusCode.map(String.init) ?? "-"
        return "#\(index)  \(status)  \(latency)"
    }

    private static func average(_ values: [TimeInterval]) -> TimeInterval {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    private static func stdev(_ values: [TimeInterval]) -> TimeInterval {
        guard values.count > 1 else { return 0 }
        let mean = average(values)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)
        return variance.squareRoot()
    }

    /// Nearest-rank percentile on a sorted list. Empty input is 0.
    static func percentile(_ sorted: [TimeInterval], _ fraction: Double) -> TimeInterval {
        guard !sorted.isEmpty else { return 0 }
        let clamped = min(max(fraction, 0), 1)
        if clamped <= 0 { return sorted[0] }
        let rank = Int(ceil(clamped * Double(sorted.count)))
        let index = min(sorted.count - 1, max(0, rank - 1))
        return sorted[index]
    }
}
