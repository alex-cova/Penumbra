import Foundation
import XCTest
@testable import Umbra

/// The facade over a recording transport, a temporary crash folder and its own defaults suite. No
/// system handlers are installed and nothing leaves the machine.
@MainActor
final class IDETelemetryTests: XCTestCase {
    private var transport: RecordingPostHogTransport!
    private var settings: IDETelemetrySettings!
    private var store: IDECrashReportStore!
    private var telemetry: IDETelemetry!

    override func setUp() async throws {
        transport = RecordingPostHogTransport()
        settings = IDETelemetrySettings(
            defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil,
            infoDictionary: [IDETelemetrySettings.InfoKeys.apiKey: TelemetryTestSupport.key]
        )
        store = IDECrashReportStore(directory: TelemetryTestSupport.temporaryDirectory())
        telemetry = makeTelemetry()
    }

    override func tearDown() async throws {
        if let store { try? FileManager.default.removeItem(at: store.directory) }
    }

    private func makeTelemetry() -> IDETelemetry {
        IDETelemetry(
            settings: settings, transport: transport, crashStore: store,
            installsSystemHandlers: false, appInfo: TelemetryTestSupport.appInfo
        )
    }

    private func sentEvents() async -> [[String: Any]] {
        await telemetry.flushNow()
        return TelemetryTestSupport.events(in: await transport.bodyData())
    }

    private func crash(_ type: String = "NSRangeException") -> IDEPendingCrash {
        IDEPendingCrash(
            type: type, value: "index 5 beyond bounds",
            frames: [IDETelemetryFrame(function: "main", module: "Umbra", inApp: true, resolved: true)],
            date: Date(timeIntervalSince1970: 1_800_000_000), appVersion: "1.2.2", source: "NSException"
        )
    }

    // MARK: Off by default

    func testWithBothSwitchesOffNothingIsBuiltOrSent() async {
        telemetry.start()
        telemetry.track("something")
        telemetry.captureError(URLError(.badServerResponse), context: "test")
        telemetry.notificationErrorPosted(category: "git")
        telemetry.receiveCrashes([crash()])
        telemetry.projectOpened(at: URL(fileURLWithPath: "/tmp"))

        XCTAssertNil(telemetry.client)
        XCTAssertFalse(settings.hasAnonymousID, "no ID is made while both switches are off")
        await telemetry.flushNow()
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(store.count, 0, "crashes are not even written while error tracking is off")
    }

    func testOnWithoutAKeySendsNothing() async {
        settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil, infoDictionary: [:])
        telemetry = makeTelemetry()
        settings.analyticsEnabled = true
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.track("something")
        XCTAssertNil(telemetry.client)
        await telemetry.flushNow()
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    // MARK: Analytics

    func testAnalyticsOnSendsLaunchAndTrackedEventsWithCommonProperties() async throws {
        settings.analyticsEnabled = true
        telemetry.start(launchProperties: ["vim_mode": true])
        telemetry.track("feature used", ["name": "x"])

        let events = await sentEvents()
        XCTAssertEqual(events.compactMap { $0["event"] as? String }, ["app launched", "feature used"])
        let launch = try XCTUnwrap(events.first?["properties"] as? [String: Any])
        XCTAssertEqual(launch["vim_mode"] as? Bool, true)
        XCTAssertEqual(launch["app_version"] as? String, "1.2.3")
        XCTAssertEqual(launch["$process_person_profile"] as? Bool, false)
        XCTAssertEqual(launch["$geoip_disable"] as? Bool, true)
        XCTAssertEqual(events.first?["distinct_id"] as? String, settings.anonymousID())
    }

    func testErrorTrackingAloneSendsNoAnalytics() async {
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.track("feature used")
        let events = await sentEvents()
        XCTAssertTrue(events.isEmpty)
    }

    func testTurningAnalyticsOffDropsQueuedAnalytics() async {
        settings.analyticsEnabled = true
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.track("feature used")
        telemetry.captureError(URLError(.timedOut), context: "test")
        settings.analyticsEnabled = false
        telemetry.track("after off")

        let events = await sentEvents()
        XCTAssertEqual(events.compactMap { $0["event"] as? String }, ["$exception"])
    }

    func testTurningBothOffRemovesTheClient() async {
        settings.analyticsEnabled = true
        telemetry.start()
        XCTAssertNotNil(telemetry.client)
        settings.analyticsEnabled = false
        XCTAssertNil(telemetry.client)
        telemetry.track("after off")
        await telemetry.flushNow()
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty, "the queued launch event is dropped with the client")
    }

    func testProjectKindReadsOnlyTopLevelMarkers() throws {
        let root = TelemetryTestSupport.temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(IDETelemetry.projectKind(at: root), "folder")
        try Data().write(to: root.appendingPathComponent("pom.xml"))
        XCTAssertEqual(IDETelemetry.projectKind(at: root), "maven")
        try Data().write(to: root.appendingPathComponent("build.gradle.kts"))
        XCTAssertEqual(IDETelemetry.projectKind(at: root), "gradle")
    }

    // MARK: Errors

    func testCaptureErrorSendsTheTypeAndContextButNotTheMessage() async throws {
        struct SecretError: Error, LocalizedError {
            var errorDescription: String? { "/Users/alex/secret/Project.java could not be read" }
        }
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.captureError(SecretError(), context: "file-read")

        let events = await sentEvents()
        XCTAssertEqual(events.count, 1)
        let properties = try XCTUnwrap(events.first?["properties"] as? [String: Any])
        let list = try XCTUnwrap(properties["$exception_list"] as? [[String: Any]])
        let exception = try XCTUnwrap(list.first)
        XCTAssertTrue((exception["type"] as? String)?.hasSuffix("SecretError") == true)
        XCTAssertEqual(exception["value"] as? String, "file-read")
        XCTAssertEqual((exception["mechanism"] as? [String: Any])?["handled"] as? Bool, true)
        let bodies = await transport.bodyData()
        let json = String(decoding: bodies.first ?? Data(), as: UTF8.self)
        XCTAssertFalse(json.contains("secret"), "the error's message never goes out")
        XCTAssertFalse(json.contains("/Users/"))
    }

    func testAnNSErrorSendsItsDomainAndCode() async throws {
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.captureError(NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [NSFilePathErrorKey: "/Users/alex/x"]), context: "save")
        let events = await sentEvents()
        let properties = try XCTUnwrap(events.first?["properties"] as? [String: Any])
        let exception = try XCTUnwrap((properties["$exception_list"] as? [[String: Any]])?.first)
        XCTAssertEqual(exception["type"] as? String, NSCocoaErrorDomain)
        XCTAssertEqual(exception["value"] as? String, "save (code 260)")
    }

    func testANotificationErrorSendsOnlyItsCategory() async throws {
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.notificationErrorPosted(category: "gradle")
        let events = await sentEvents()
        let properties = try XCTUnwrap(events.first?["properties"] as? [String: Any])
        let exception = try XCTUnwrap((properties["$exception_list"] as? [[String: Any]])?.first)
        XCTAssertEqual(exception["type"] as? String, "UmbraErrorNotification")
        XCTAssertEqual(exception["value"] as? String, "gradle")
    }

    func testStoredCrashesAreSentOnceErrorTrackingCanSend() async throws {
        store.write(crash())
        settings.errorTrackingEnabled = true
        telemetry.start()

        let events = await sentEvents()
        XCTAssertEqual(store.count, 0, "a sent crash is deleted")
        let properties = try XCTUnwrap(events.first?["properties"] as? [String: Any])
        XCTAssertEqual(properties["$exception_level"] as? String, "fatal")
        XCTAssertEqual(properties["crashed_app_version"] as? String, "1.2.2")
        let exception = try XCTUnwrap((properties["$exception_list"] as? [[String: Any]])?.first)
        XCTAssertEqual(exception["type"] as? String, "NSRangeException")
        XCTAssertEqual((exception["mechanism"] as? [String: Any])?["handled"] as? Bool, false)
        let frames = try XCTUnwrap((exception["stacktrace"] as? [String: Any])?["frames"] as? [[String: Any]])
        XCTAssertEqual(frames.first?["platform"] as? String, "custom")
        XCTAssertEqual(frames.first?["lang"] as? String, "swift")
    }

    func testCrashesWaitOnDiskWhileNoKeyIsSet() {
        settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil, infoDictionary: [:])
        telemetry = makeTelemetry()
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.receiveCrashes([crash()])
        XCTAssertEqual(store.count, 1)
    }

    func testTurningErrorTrackingOffDeletesStoredCrashes() {
        settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil, infoDictionary: [:])
        telemetry = makeTelemetry()
        settings.errorTrackingEnabled = true
        telemetry.start()
        telemetry.receiveCrashes([crash()])
        settings.errorTrackingEnabled = false
        XCTAssertEqual(store.count, 0)
    }
}
