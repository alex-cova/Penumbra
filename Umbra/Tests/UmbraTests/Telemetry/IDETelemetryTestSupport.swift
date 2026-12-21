import Foundation
@testable import Umbra

/// Records every request instead of sending it, and answers with `status`.
actor RecordingPostHogTransport: IDEPostHogTransport {
    private(set) var requests: [URLRequest] = []
    var status = 200
    var error: (any Error)?

    func setStatus(_ status: Int) { self.status = status }
    func setError(_ error: (any Error)?) { self.error = error }

    func send(_ request: URLRequest) async throws -> Int {
        requests.append(request)
        if let error { throw error }
        return status
    }

    /// The JSON bodies of every request so far.
    func bodyData() -> [Data] {
        requests.compactMap(\.httpBody)
    }

    /// The event names of every request so far, in order.
    func eventNames() -> [String] {
        bodyData().compactMap(TelemetryTestSupport.json).flatMap { body in
            (body["batch"] as? [[String: Any]] ?? []).compactMap { $0["event"] as? String }
        }
    }
}

enum TelemetryTestSupport {
    static let key = "phc_testProjectKey123"

    /// A fresh, empty defaults suite.
    static func defaults(_ name: String = #function) -> UserDefaults {
        let suite = "umbra.telemetry.tests.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-telemetry-tests-\(UUID().uuidString)", isDirectory: true)
    }

    static func json(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Every event of every request, decoded.
    static func events(in bodies: [Data]) -> [[String: Any]] {
        bodies.compactMap(json).flatMap { $0["batch"] as? [[String: Any]] ?? [] }
    }

    static let appInfo = IDETelemetry.AppInfo(version: "1.2.3", build: "123", osVersion: "26.1.0", architecture: "arm64")
}
