import Foundation

/// Sends one request. A protocol so tests can record what would have gone out.
protocol IDEPostHogTransport: Sendable {
    /// Sends `request` and returns the HTTP status code.
    func send(_ request: URLRequest) async throws -> Int
}

/// The real transport: an ephemeral session with no cookies, cache or stored credentials.
struct IDEURLSessionPostHogTransport: IDEPostHogTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest) async throws -> Int {
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

/// A small PostHog capture client: events wait in memory and go to `/batch/` every
/// `flushInterval`, sooner when `batchSize` are waiting, and once more as Umbra quits. Nothing is
/// written to disk; a failed send is retried at the next flush and the queue is capped.
///
/// Umbra talks to PostHog's public capture API itself instead of linking posthog-ios: no extra
/// package in the SwiftPM and Xcode builds, nothing initialized while the switches are off, and
/// every property that leaves the Mac is one this module put there.
actor IDEPostHogClient {
    nonisolated let configuration: IDETelemetryConfiguration
    nonisolated let distinctID: String

    private let transport: any IDEPostHogTransport
    private let capacity: Int
    private let batchSize: Int
    private let flushInterval: Duration
    private var queue: [IDETelemetryEvent] = []
    private var scheduledFlush: Task<Void, Never>?
    private var isSending = false

    init(
        configuration: IDETelemetryConfiguration,
        distinctID: String,
        transport: any IDEPostHogTransport,
        capacity: Int = 200,
        batchSize: Int = 50,
        flushInterval: Duration = .seconds(30)
    ) {
        self.configuration = configuration
        self.distinctID = distinctID
        self.transport = transport
        self.capacity = max(capacity, 1)
        self.batchSize = max(batchSize, 1)
        self.flushInterval = flushInterval
    }

    /// The events not yet sent, oldest first.
    var pendingEvents: [IDETelemetryEvent] { queue }

    func enqueue(_ event: IDETelemetryEvent) {
        queue.append(event)
        if queue.count > capacity {
            queue.removeFirst(queue.count - capacity)
        }
        if queue.count >= batchSize {
            Task { await self.flush() }
        } else {
            scheduleFlush()
        }
    }

    /// Drops waiting events of one kind (analytics when it is turned off).
    func discard(_ kind: IDETelemetryEvent.Kind) {
        queue.removeAll { $0.kind == kind }
    }

    /// Drops everything and stops the timer.
    func discardAll() {
        queue.removeAll()
        scheduledFlush?.cancel()
        scheduledFlush = nil
    }

    /// Sends one batch. Returns false when the send failed and events are still waiting for a retry.
    @discardableResult
    func flush() async -> Bool {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        guard !isSending, !queue.isEmpty else { return true }
        isSending = true
        let batch = Array(queue.prefix(batchSize))
        let sentIDs = Set(batch.map(\.uuid))
        var succeeded = false
        if let request = makeRequest(for: batch) {
            do {
                let status = try await transport.send(request)
                switch status {
                case 200..<300:
                    succeeded = true
                    queue.removeAll { sentIDs.contains($0.uuid) }
                case 413:
                    // Too large: drop the oldest event so the next batch can go.
                    if let first = batch.first { queue.removeAll { $0.uuid == first.uuid } }
                case 400..<500 where status != 408 && status != 429:
                    // A bad key or a malformed event will not get better by retrying.
                    queue.removeAll { sentIDs.contains($0.uuid) }
                default:
                    break
                }
            } catch {
                // Offline or a timeout: keep them for the next flush.
            }
        } else {
            queue.removeAll { sentIDs.contains($0.uuid) }
        }
        isSending = false
        if !queue.isEmpty { scheduleFlush() }
        return succeeded
    }

    /// Sends everything waiting, batch after batch, stopping at the first failure.
    func flushAll() async {
        while !queue.isEmpty, !isSending {
            guard await flush() else { return }
        }
    }

    private func scheduleFlush() {
        guard scheduledFlush == nil else { return }
        let interval = flushInterval
        scheduledFlush = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    // MARK: Request

    private struct Body: Encodable {
        let apiKey: String
        let batch: [Item]

        enum CodingKeys: String, CodingKey {
            case apiKey = "api_key"
            case batch
        }
    }

    private struct Item: Encodable {
        let event: String
        let distinctID: String
        let uuid: String
        let timestamp: String
        let properties: [String: IDETelemetryValue]

        enum CodingKeys: String, CodingKey {
            case event
            case distinctID = "distinct_id"
            case uuid
            case timestamp
            case properties
        }
    }

    func makeRequest(for events: [IDETelemetryEvent]) -> URLRequest? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let body = Body(
            apiKey: configuration.apiKey,
            batch: events.map { event in
                Item(
                    event: event.name,
                    distinctID: distinctID,
                    uuid: event.uuid.uuidString.lowercased(),
                    timestamp: formatter.string(from: event.timestamp),
                    properties: event.properties
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(body) else { return nil }
        var request = URLRequest(url: configuration.batchURL)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Umbra", forHTTPHeaderField: "User-Agent")
        return request
    }
}
