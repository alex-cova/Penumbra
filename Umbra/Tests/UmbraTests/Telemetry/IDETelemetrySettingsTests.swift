import Foundation
import XCTest
@testable import Umbra

@MainActor
final class IDETelemetrySettingsTests: XCTestCase {
    func testBothSwitchesAreOffByDefault() {
        let settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil, infoDictionary: [:])
        XCTAssertFalse(settings.errorTrackingEnabled)
        XCTAssertFalse(settings.analyticsEnabled)
        XCTAssertFalse(settings.isAnyEnabled)
        XCTAssertFalse(settings.hasAnonymousID, "no ID exists before a switch is turned on")
    }

    func testNoKeyMeansNoConfiguration() {
        let settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil, infoDictionary: [:])
        XCTAssertNil(settings.configuration)
    }

    func testUmbrasOwnProjectKeyIsUsedWhenNothingElseIsSet() {
        let settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), infoDictionary: [:])
        XCTAssertTrue(IDETelemetrySettings.isProjectAPIKey(IDETelemetrySettings.umbraProjectAPIKey))
        XCTAssertEqual(settings.configuration?.apiKey, IDETelemetrySettings.umbraProjectAPIKey)
        XCTAssertFalse(settings.isAnyEnabled, "a key alone turns nothing on")
    }

    func testBundledKeyAndDefaultHost() {
        let settings = IDETelemetrySettings(
            defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil,
            infoDictionary: [IDETelemetrySettings.InfoKeys.apiKey: TelemetryTestSupport.key]
        )
        XCTAssertEqual(settings.configuration?.apiKey, TelemetryTestSupport.key)
        XCTAssertEqual(settings.configuration?.host.absoluteString, IDETelemetrySettings.defaultHost)
        XCTAssertEqual(settings.configuration?.batchURL.absoluteString, "https://us.i.posthog.com/batch/")
    }

    func testAnUnexpandedBuildSettingIsNotAKey() {
        let settings = IDETelemetrySettings(
            defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil,
            infoDictionary: [
                IDETelemetrySettings.InfoKeys.apiKey: "$(UMBRA_POSTHOG_API_KEY)",
                IDETelemetrySettings.InfoKeys.host: "",
            ]
        )
        XCTAssertNil(settings.bundledAPIKey)
        XCTAssertNil(settings.bundledHost)
        XCTAssertNil(settings.configuration)
    }

    func testTypedKeyAndHostWinOverTheBundledOnes() {
        let settings = IDETelemetrySettings(
            defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil,
            infoDictionary: [
                IDETelemetrySettings.InfoKeys.apiKey: "phc_bundled",
                IDETelemetrySettings.InfoKeys.host: "https://bundled.example.com",
            ]
        )
        settings.apiKeyOverride = "  phc_typed  "
        settings.hostOverride = "https://eu.i.posthog.com"
        XCTAssertEqual(settings.configuration?.apiKey, "phc_typed")
        XCTAssertEqual(settings.configuration?.host.absoluteString, "https://eu.i.posthog.com")
    }

    func testAPersonalKeyIsRefusedAndDoesNotFallBack() {
        let settings = IDETelemetrySettings(
            defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil,
            infoDictionary: [IDETelemetrySettings.InfoKeys.apiKey: "phc_bundled"]
        )
        settings.apiKeyOverride = "phx_secretPersonalKey"
        XCTAssertNil(settings.configuration)
        XCTAssertNotNil(settings.apiKeyProblem)
    }

    func testOnlyHTTPSHostsAreAccepted() {
        XCTAssertNil(IDETelemetrySettings.hostURL("http://us.i.posthog.com"))
        XCTAssertNil(IDETelemetrySettings.hostURL("us.i.posthog.com"))
        XCTAssertNil(IDETelemetrySettings.hostURL("https://host.example.com/?a=b"))
        XCTAssertNotNil(IDETelemetrySettings.hostURL("https://proxy.example.com/ingest"))
        XCTAssertEqual(
            IDETelemetryConfiguration(apiKey: "phc_x1234", host: URL(string: "https://proxy.example.com/ingest")!).batchURL.absoluteString,
            "https://proxy.example.com/ingest/batch/"
        )
    }

    func testSwitchesPersistAndNotify() {
        let defaults = TelemetryTestSupport.defaults()
        let settings = IDETelemetrySettings(defaults: defaults, builtInAPIKey: nil, infoDictionary: [:])
        var changes = 0
        settings.onChange = { changes += 1 }
        settings.analyticsEnabled = true
        settings.errorTrackingEnabled = true
        settings.analyticsEnabled = true // unchanged: no second notification
        XCTAssertEqual(changes, 2)
        let reloaded = IDETelemetrySettings(defaults: defaults, builtInAPIKey: nil, infoDictionary: [:])
        XCTAssertTrue(reloaded.analyticsEnabled)
        XCTAssertTrue(reloaded.errorTrackingEnabled)
    }

    func testAnonymousIDIsStableUntilReset() {
        let settings = IDETelemetrySettings(defaults: TelemetryTestSupport.defaults(), builtInAPIKey: nil, infoDictionary: [:])
        let first = settings.anonymousID()
        XCTAssertEqual(settings.anonymousID(), first)
        settings.resetAnonymousID()
        XCTAssertFalse(settings.hasAnonymousID)
        XCTAssertNotEqual(settings.anonymousID(), first)
    }
}
