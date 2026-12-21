import Foundation
import MetricKit

/// Umbra's opt-in PostHog telemetry: error tracking and usage analytics, each behind its own switch
/// in Settings ▸ Privacy, **both off by default**. While a switch is off its events are never built,
/// queued or sent; with both off there is no client, no anonymous ID, no crash handler and no
/// MetricKit subscriber. Events never carry file contents, paths, project names or code: analytics
/// properties are app settings and counts, and error events carry a type name, a scrubbed reason and
/// stack frames (function symbols only).
///
/// `start()` runs once at launch. `track` and `captureError` are safe to call from anywhere on the
/// main actor and do nothing while their switch is off.
@MainActor
final class IDETelemetry {
    static let shared = IDETelemetry()

    let settings: IDETelemetrySettings
    /// Where events would go right now, or nil when nothing can be sent.
    private(set) var client: IDEPostHogClient?

    private let transport: any IDEPostHogTransport
    private let crashStore: IDECrashReportStore
    private let installsSystemHandlers: Bool
    private let appInfo: AppInfo
    private var metricKitSubscriber: IDEMetricKitCrashSubscriber?
    private var isStarted = false
    private var launchDate = Date()
    /// Enqueues run in order through this chain, so events reach the client in the order they were made.
    private var lastEnqueue: Task<Void, Never>?

    struct AppInfo: Sendable {
        var version: String
        var build: String
        var osVersion: String
        var architecture: String
        /// `swift run` or an Xcode debug run, not a released .app: PostHog filters these out as
        /// test traffic (`dev_build`).
        var isDevBuild: Bool = false

        private static var isDebugBuild: Bool {
            #if DEBUG
            true
            #else
            false
            #endif
        }

        static var current: AppInfo {
            let info = Bundle.main.infoDictionary ?? [:]
            let os = ProcessInfo.processInfo.operatingSystemVersion
            #if arch(arm64)
            let architecture = "arm64"
            #else
            let architecture = "x86_64"
            #endif
            return AppInfo(
                version: info["CFBundleShortVersionString"] as? String ?? "dev",
                build: info["CFBundleVersion"] as? String ?? "dev",
                osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                architecture: architecture,
                isDevBuild: Bundle.main.bundleURL.pathExtension != "app" || isDebugBuild
            )
        }
    }

    init(
        settings: IDETelemetrySettings = .shared,
        transport: any IDEPostHogTransport = IDEURLSessionPostHogTransport(),
        crashStore: IDECrashReportStore = .default,
        installsSystemHandlers: Bool = true,
        appInfo: AppInfo = .current
    ) {
        self.settings = settings
        self.transport = transport
        self.crashStore = crashStore
        self.installsSystemHandlers = installsSystemHandlers
        self.appInfo = appInfo
    }

    /// Applies the saved switches. Called once from `applicationDidFinishLaunching`.
    func start(launchProperties: [String: IDETelemetryValue] = [:]) {
        guard !isStarted else { return }
        isStarted = true
        launchDate = Date()
        settings.onChange = { [weak self] in self?.apply() }
        apply()
        track("app launched", launchProperties)
    }

    /// Whether events of each kind are being collected right now.
    var isSendingErrors: Bool { settings.errorTrackingEnabled && client != nil }
    var isSendingAnalytics: Bool { settings.analyticsEnabled && client != nil }

    // MARK: Analytics

    /// A usage event. Does nothing unless analytics is on and a project key is set. `properties`
    /// must hold no paths, file names, project names or text the user typed.
    func track(_ name: String, _ properties: [String: IDETelemetryValue] = [:]) {
        guard settings.analyticsEnabled, client != nil else { return }
        enqueue(IDETelemetryEvent(kind: .analytics, name: name, properties: commonProperties.merging(properties) { $1 }))
    }

    /// `project opened`, with the build system found at the folder's top level and nothing else
    /// about it. The folder is only looked at while analytics is on.
    func projectOpened(at root: URL) {
        guard settings.analyticsEnabled, client != nil else { return }
        Task { [weak self] in
            let kind = await Task.detached(priority: .utility) { Self.projectKind(at: root) }.value
            self?.track("project opened", ["project_kind": .string(kind)])
        }
    }

    nonisolated static func projectKind(at root: URL) -> String {
        let manager = FileManager.default
        func exists(_ name: String) -> Bool { manager.fileExists(atPath: root.appendingPathComponent(name).path) }
        if exists("settings.gradle") || exists("settings.gradle.kts") || exists("build.gradle") || exists("build.gradle.kts") {
            return "gradle"
        }
        if exists("pom.xml") { return "maven" }
        if exists("Package.swift") { return "swiftpm" }
        let entries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        if entries.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { return "xcode" }
        if exists("package.json") { return "npm" }
        if exists("Cargo.toml") { return "cargo" }
        if exists("go.mod") { return "go" }
        return "folder"
    }

    // MARK: Errors

    /// A handled error. Sends its type (and an `NSError`'s domain and code) with the stack it was
    /// reported from, never its message, which can hold paths or code. `context` is a fixed name
    /// for the place that reported it, such as `"gradle-sync"`.
    func captureError(_ error: any Error, context: String) {
        guard settings.errorTrackingEnabled, client != nil else { return }
        let nsError = error as NSError
        let type: String
        var value = context
        if error is any CustomNSError || nsError.domain.hasPrefix("NS") || nsError.domain.hasPrefix("kCF") {
            type = nsError.domain
            value += " (code \(nsError.code))"
        } else {
            type = String(reflecting: Swift.type(of: error))
        }
        captureIssue(type: type, value: value, symbols: Thread.callStackSymbols, source: "captureError")
    }

    /// An error Umbra showed as an error notification: only its category goes out, not its title or
    /// detail, which name files and branches.
    func notificationErrorPosted(category: String) {
        guard settings.errorTrackingEnabled, client != nil else { return }
        captureIssue(type: "UmbraErrorNotification", value: category, symbols: Thread.callStackSymbols, source: "notification")
    }

    private func captureIssue(type: String, value: String, symbols: [String], source: String) {
        // Skip this method and the one that called it.
        let frames = IDETelemetryExceptions.frames(fromCallStackSymbols: symbols, dropping: 2)
        let properties = IDETelemetryExceptions.properties(
            type: type, value: IDETelemetryScrubber.scrub(value), frames: frames,
            handled: true, level: .error, source: source
        )
        enqueue(IDETelemetryEvent(kind: .error, name: "$exception", properties: commonProperties.merging(properties) { $1 }))
    }

    /// Crashes found on disk or delivered by MetricKit.
    func receiveCrashes(_ crashes: [IDEPendingCrash]) {
        guard settings.errorTrackingEnabled else { return }
        guard client != nil else {
            // Error tracking is on but no key is set yet: keep them for when one is.
            crashes.forEach(crashStore.write)
            return
        }
        for crash in crashes {
            var properties = IDETelemetryExceptions.properties(
                type: crash.type, value: crash.value, frames: crash.frames,
                handled: false, level: .fatal, source: crash.source
            )
            properties["crashed_app_version"] = .string(crash.appVersion)
            enqueue(IDETelemetryEvent(
                kind: .error, name: "$exception",
                properties: commonProperties.merging(properties) { $1 },
                timestamp: crash.date
            ))
        }
    }

    // MARK: Quitting

    /// `app quit` and one last flush, waiting up to `timeout` so quitting is never held up long.
    func applicationWillTerminate(timeout: TimeInterval = 2) {
        guard let client else { return }
        let minutes = Int(Date().timeIntervalSince(launchDate) / 60)
        let final: IDETelemetryEvent? = settings.analyticsEnabled
            ? IDETelemetryEvent(
                kind: .analytics, name: "app quit",
                properties: commonProperties.merging(["session_minutes": .int(minutes)]) { $1 }
            )
            : nil
        let pending = lastEnqueue
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await pending?.value
            if let final { await client.enqueue(final) }
            await client.flushAll()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Waits for queued events to reach the client and sends them. For tests and the quit path.
    func flushNow() async {
        await lastEnqueue?.value
        await client?.flushAll()
    }

    /// The client's waiting events, after every enqueue so far has landed. For tests.
    func pendingEvents() async -> [IDETelemetryEvent] {
        await lastEnqueue?.value
        return await client?.pendingEvents ?? []
    }

    // MARK: State

    /// Brings the client and the crash handlers in line with the switches.
    private func apply() {
        let wanted = settings.isAnyEnabled ? settings.configuration : nil
        if let wanted {
            let distinctID = settings.anonymousID()
            if client?.configuration != wanted || client?.distinctID != distinctID {
                discardClient()
                client = IDEPostHogClient(configuration: wanted, distinctID: distinctID, transport: transport)
            }
        } else {
            discardClient()
        }

        if let client, !settings.analyticsEnabled {
            chain { await client.discard(.analytics) }
        }
        if let client, !settings.errorTrackingEnabled {
            chain { await client.discard(.error) }
        }

        if settings.errorTrackingEnabled {
            installCrashCapture()
            // Crashes from an earlier run go out now that they can.
            if client != nil {
                let stored = crashStore.takeAll()
                if !stored.isEmpty { receiveCrashes(stored) }
            }
        } else {
            uninstallCrashCapture()
            crashStore.removeAll()
        }
    }

    private func discardClient() {
        guard let old = client else { return }
        client = nil
        chain { await old.discardAll() }
    }

    private func installCrashCapture() {
        guard installsSystemHandlers else { return }
        IDEUncaughtExceptionCapture.install(store: crashStore, appVersion: appInfo.version)
        guard metricKitSubscriber == nil else { return }
        let subscriber = IDEMetricKitCrashSubscriber { [weak self] crashes in
            Task { @MainActor [weak self] in self?.receiveCrashes(crashes) }
        }
        metricKitSubscriber = subscriber
        MXMetricManager.shared.add(subscriber)
    }

    private func uninstallCrashCapture() {
        guard installsSystemHandlers else { return }
        IDEUncaughtExceptionCapture.uninstall()
        if let subscriber = metricKitSubscriber {
            MXMetricManager.shared.remove(subscriber)
            metricKitSubscriber = nil
        }
    }

    private func enqueue(_ event: IDETelemetryEvent) {
        guard let client else { return }
        chain { await client.enqueue(event) }
    }

    private func chain(_ work: @escaping @Sendable () async -> Void) {
        let previous = lastEnqueue
        // Detached: the chain only talks to the client actor, and the quit path waits on it with
        // the main thread blocked.
        lastEnqueue = Task.detached {
            await previous?.value
            await work()
        }
    }

    /// Sent with every event: the app and OS version, and flags that keep PostHog from building a
    /// person profile or looking up a location.
    private var commonProperties: [String: IDETelemetryValue] {
        [
            "$lib": "umbra",
            "$lib_version": .string(appInfo.version),
            "$os": "macOS",
            "$os_version": .string(appInfo.osVersion),
            "app_version": .string(appInfo.version),
            "app_build": .string(appInfo.build),
            "arch": .string(appInfo.architecture),
            "dev_build": .bool(appInfo.isDevBuild),
            "$process_person_profile": false,
            "$geoip_disable": true,
        ]
    }
}
