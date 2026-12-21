import Foundation
import Observation

/// Where PostHog events go: a project API key and the ingestion host.
struct IDETelemetryConfiguration: Sendable, Equatable {
    let apiKey: String
    let host: URL

    /// PostHog's batch capture endpoint under `host` (a reverse-proxy path is kept).
    var batchURL: URL { host.appending(path: "batch/") }
}

/// Settings ▸ Privacy. Error tracking and usage analytics are separate switches and **both are off
/// until the user turns them on**; nothing is collected, stored or sent while a switch is off.
///
/// The PostHog project API key and host can be set here or shipped in the app's Info.plist
/// (`UmbraPostHogAPIKey`, `UmbraPostHogHost`, written by `Scripts/build-app.sh` from
/// `UMBRA_POSTHOG_API_KEY` / `UMBRA_POSTHOG_HOST`). A value typed here wins over the bundled one.
/// Only a project key (`phc_…`) is accepted: a personal key (`phx_…`) is a secret and is refused.
@MainActor
@Observable
final class IDETelemetrySettings {
    static let shared = IDETelemetrySettings()

    static let defaultHost = "https://us.i.posthog.com"

    /// Umbra's own PostHog project ("Umbra", US Cloud). A project API key is public by design: it
    /// can only send events, never read them, which is why it ships in the app like any PostHog
    /// web snippet. Info.plist (`UmbraPostHogAPIKey`) or Settings can replace it.
    static let umbraProjectAPIKey = "phc_lB9bRaDpAyOQsU04RiGIYIpV9RaC6CRKzc2gyjFyUQE"

    enum Keys {
        static let errorTracking = "com.umbra.telemetry.errorTracking"
        static let analytics = "com.umbra.telemetry.analytics"
        static let apiKey = "com.umbra.telemetry.posthogAPIKey"
        static let host = "com.umbra.telemetry.posthogHost"
        static let anonymousID = "com.umbra.telemetry.anonymousID"
    }

    enum InfoKeys {
        static let apiKey = "UmbraPostHogAPIKey"
        static let host = "UmbraPostHogHost"
    }

    /// Crashes, uncaught exceptions and errors Umbra reports. Off by default.
    var errorTrackingEnabled: Bool {
        didSet {
            guard errorTrackingEnabled != oldValue else { return }
            defaults.set(errorTrackingEnabled, forKey: Keys.errorTracking)
            onChange?()
        }
    }

    /// Anonymous usage events (app launched, project opened…). Off by default.
    var analyticsEnabled: Bool {
        didSet {
            guard analyticsEnabled != oldValue else { return }
            defaults.set(analyticsEnabled, forKey: Keys.analytics)
            onChange?()
        }
    }

    /// The project API key typed in Settings; empty uses the bundled one.
    var apiKeyOverride: String {
        didSet {
            guard apiKeyOverride != oldValue else { return }
            defaults.set(apiKeyOverride, forKey: Keys.apiKey)
            onChange?()
        }
    }

    /// The host typed in Settings; empty uses the bundled one, then PostHog US Cloud.
    var hostOverride: String {
        didSet {
            guard hostOverride != oldValue else { return }
            defaults.set(hostOverride, forKey: Keys.host)
            onChange?()
        }
    }

    /// The project key that came with the app (Info.plist, else Umbra's own), when valid.
    let bundledAPIKey: String?
    /// The host that came with the app, when it holds a valid one.
    let bundledHost: URL?

    /// Called after any switch or field changes; `IDETelemetry` applies the new state.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    @ObservationIgnored private let defaults: UserDefaults

    init(
        defaults: UserDefaults = .standard,
        builtInAPIKey: String? = IDETelemetrySettings.umbraProjectAPIKey,
        infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]
    ) {
        self.defaults = defaults
        // `bool(forKey:)` is false for a key never written: both switches start off.
        errorTrackingEnabled = defaults.bool(forKey: Keys.errorTracking)
        analyticsEnabled = defaults.bool(forKey: Keys.analytics)
        apiKeyOverride = defaults.string(forKey: Keys.apiKey) ?? ""
        hostOverride = defaults.string(forKey: Keys.host) ?? ""
        hasAnonymousID = defaults.string(forKey: Keys.anonymousID)?.isEmpty == false
        let bundledKey = (infoDictionary[InfoKeys.apiKey] as? String).map(Self.trimmed)
        bundledAPIKey = bundledKey.flatMap { Self.isProjectAPIKey($0) ? $0 : nil }
            ?? builtInAPIKey.flatMap { Self.isProjectAPIKey($0) ? $0 : nil }
        bundledHost = (infoDictionary[InfoKeys.host] as? String).flatMap(Self.hostURL)
    }

    /// Either switch is on.
    var isAnyEnabled: Bool { errorTrackingEnabled || analyticsEnabled }

    /// The key that would be used: the typed one when it is valid, else the bundled one. A typed
    /// value that is not a project key disables sending rather than falling back, so a typo never
    /// sends to a project the user did not mean.
    var effectiveAPIKey: String? {
        let typed = Self.trimmed(apiKeyOverride)
        if !typed.isEmpty { return Self.isProjectAPIKey(typed) ? typed : nil }
        return bundledAPIKey
    }

    /// The host that would be used, or nil when the typed host is not a valid https URL.
    var effectiveHost: URL? {
        let typed = Self.trimmed(hostOverride)
        if !typed.isEmpty { return Self.hostURL(typed) }
        return bundledHost ?? URL(string: Self.defaultHost)
    }

    /// Where events would go, or nil when no valid key and host are set.
    var configuration: IDETelemetryConfiguration? {
        guard let apiKey = effectiveAPIKey, let host = effectiveHost else { return nil }
        return IDETelemetryConfiguration(apiKey: apiKey, host: host)
    }

    /// What is wrong with the typed key, for the field's message.
    var apiKeyProblem: String? {
        let typed = Self.trimmed(apiKeyOverride)
        guard !typed.isEmpty else { return nil }
        if typed.hasPrefix("phx_") {
            return "That is a personal API key, which is a secret. Use the project API key (phc_…) from Project Settings."
        }
        return Self.isProjectAPIKey(typed) ? nil : "A PostHog project API key starts with phc_."
    }

    /// What is wrong with the typed host, for the field's message.
    var hostProblem: String? {
        let typed = Self.trimmed(hostOverride)
        guard !typed.isEmpty else { return nil }
        return Self.hostURL(typed) == nil ? "Use an https address, such as \(Self.defaultHost)." : nil
    }

    /// The random ID events are sent under. It is made the first time it is needed (never while
    /// both switches are off) and names no person, machine or account.
    func anonymousID() -> String {
        if let stored = defaults.string(forKey: Keys.anonymousID), !stored.isEmpty { return stored }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Keys.anonymousID)
        hasAnonymousID = true
        return id
    }

    /// Whether an anonymous ID exists yet.
    private(set) var hasAnonymousID: Bool

    /// Forgets the anonymous ID; the next event (if a switch is on) starts a new one.
    func resetAnonymousID() {
        defaults.removeObject(forKey: Keys.anonymousID)
        hasAnonymousID = false
        onChange?()
    }

    nonisolated static func isProjectAPIKey(_ value: String) -> Bool {
        guard value.hasPrefix("phc_"), (8...128).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte == 45
        }
    }

    nonisolated static func hostURL(_ raw: String) -> URL? {
        let value = trimmed(raw)
        guard !value.isEmpty, let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil
        else { return nil }
        return components.url
    }

    nonisolated private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
