import Foundation
import XCTest
@testable import Umbra

final class IDEPostHogClientTests: XCTestCase {
    private let configuration = IDETelemetryConfiguration(
        apiKey: TelemetryTestSupport.key, host: URL(string: "https://us.i.posthog.com")!
    )

    private func makeClient(
        transport: RecordingPostHogTransport,
        capacity: Int = 200,
        batchSize: Int = 50
    ) -> IDEPostHogClient {
        IDEPostHogClient(
            configuration: configuration, distinctID: "anon-1", transport: transport,
            capacity: capacity, batchSize: batchSize, flushInterval: .seconds(3600)
        )
    }

    private func event(_ name: String, kind: IDETelemetryEvent.Kind = .analytics) -> IDETelemetryEvent {
        IDETelemetryEvent(kind: kind, name: name, properties: ["n": "1"])
    }

    func testNothingIsSentBeforeAFlush() async {
        let transport = RecordingPostHogTransport()
        let client = makeClient(transport: transport)
        await client.enqueue(event("a"))
        let sent = await transport.requests.count
        XCTAssertEqual(sent, 0)
    }

    func testFlushPostsOneBatchToTheBatchEndpoint() async throws {
        let transport = RecordingPostHogTransport()
        let client = makeClient(transport: transport)
        await client.enqueue(event("a"))
        await client.enqueue(event("b"))
        await client.flushAll()

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://us.i.posthog.com/batch/")
        XCTAssertEqual(requests.first?.httpMethod, "POST")
        let data = await transport.bodyData()
        let body = try XCTUnwrap(data.first.flatMap(TelemetryTestSupport.json))
        XCTAssertEqual(body["api_key"] as? String, TelemetryTestSupport.key)
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.compactMap { $0["event"] as? String }, ["a", "b"])
        XCTAssertEqual(batch.first?["distinct_id"] as? String, "anon-1")
        XCTAssertNotNil(batch.first?["uuid"] as? String)
        XCTAssertNotNil(batch.first?["timestamp"] as? String)
        let pending = await client.pendingEvents
        XCTAssertTrue(pending.isEmpty)
    }

    func testAServerErrorKeepsTheEventsForTheNextFlush() async {
        let transport = RecordingPostHogTransport()
        await transport.setStatus(503)
        let client = makeClient(transport: transport)
        await client.enqueue(event("a"))
        let ok = await client.flush()
        XCTAssertFalse(ok)
        var pending = await client.pendingEvents
        XCTAssertEqual(pending.map(\.name), ["a"])

        await transport.setStatus(200)
        await client.flushAll()
        pending = await client.pendingEvents
        XCTAssertTrue(pending.isEmpty)
        let names = await transport.eventNames()
        XCTAssertEqual(names, ["a", "a"])
    }

    func testBeingOfflineKeepsTheEvents() async {
        let transport = RecordingPostHogTransport()
        await transport.setError(URLError(.notConnectedToInternet))
        let client = makeClient(transport: transport)
        await client.enqueue(event("a"))
        await client.flushAll()
        let pending = await client.pendingEvents
        XCTAssertEqual(pending.count, 1)
    }

    func testARejectedBatchIsDropped() async {
        let transport = RecordingPostHogTransport()
        await transport.setStatus(401)
        let client = makeClient(transport: transport)
        await client.enqueue(event("a"))
        await client.flush()
        let pending = await client.pendingEvents
        XCTAssertTrue(pending.isEmpty, "a bad key will not get better by retrying")
    }

    func testTheQueueIsCappedOldestFirst() async {
        let transport = RecordingPostHogTransport()
        let client = makeClient(transport: transport, capacity: 3)
        for name in ["a", "b", "c", "d", "e"] {
            await client.enqueue(event(name))
        }
        let pending = await client.pendingEvents
        XCTAssertEqual(pending.map(\.name), ["c", "d", "e"])
    }

    func testFlushAllSendsEveryBatch() async {
        let transport = RecordingPostHogTransport()
        let client = makeClient(transport: transport, batchSize: 100)
        for index in 0..<5 {
            await client.enqueue(event("e\(index)"))
        }
        await client.flushAll()
        let names = await transport.eventNames()
        XCTAssertEqual(names, ["e0", "e1", "e2", "e3", "e4"])
    }

    func testDiscardDropsOneKind() async {
        let transport = RecordingPostHogTransport()
        let client = makeClient(transport: transport)
        await client.enqueue(event("usage"))
        await client.enqueue(event("$exception", kind: .error))
        await client.discard(.analytics)
        let pending = await client.pendingEvents
        XCTAssertEqual(pending.map(\.name), ["$exception"])
    }
}
