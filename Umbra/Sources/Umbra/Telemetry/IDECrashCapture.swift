import Foundation
import MetricKit

/// Crashes waiting to be sent: one JSON file each, in Application Support. Written only while
/// error tracking is on, read and deleted when they are sent, and all deleted when it is turned off.
struct IDECrashReportStore: Sendable {
    /// At most this many are kept; older ones are dropped.
    static let capacity = 5

    let directory: URL

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("Telemetry", isDirectory: true)
            .appendingPathComponent("PendingCrashes", isDirectory: true)
    }

    static let `default` = IDECrashReportStore(directory: defaultDirectory)

    /// Synchronous: it also runs in the uncaught-exception handler, as the process goes down.
    func write(_ crash: IDEPendingCrash) {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(crash) else { return }
        let name = "crash-\(Int(crash.date.timeIntervalSince1970 * 1000))-\(UUID().uuidString).json"
        try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        trim()
    }

    /// Every stored crash, oldest first, deleting each as it is read.
    func takeAll() -> [IDEPendingCrash] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files().compactMap { url in
            defer { try? FileManager.default.removeItem(at: url) }
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(IDEPendingCrash.self, from: data)
        }
    }

    func removeAll() {
        for url in files() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    var count: Int { files().count }

    private func files() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.lastPathComponent.hasPrefix("crash-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func trim() {
        let stored = files()
        guard stored.count > Self.capacity else { return }
        for url in stored.prefix(stored.count - Self.capacity) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Writes an uncaught Objective-C exception to the crash store as the process goes down, so it is
/// sent on the next launch. Installed only while error tracking is on.
enum IDEUncaughtExceptionCapture {
    // Written on the main actor when error tracking is switched; read by the handler, which runs
    // once, as the process ends.
    nonisolated(unsafe) private static var store: IDECrashReportStore?
    nonisolated(unsafe) private static var appVersion = ""
    nonisolated(unsafe) private static var previousHandler: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) private static var isInstalled = false

    @MainActor
    static func install(store: IDECrashReportStore, appVersion: String) {
        Self.store = store
        Self.appVersion = appVersion
        guard !isInstalled else { return }
        isInstalled = true
        previousHandler = NSGetUncaughtExceptionHandler()
        setHandler()
    }

    /// Not on the main actor: a C function pointer cannot carry an actor.
    private static func setHandler() {
        NSSetUncaughtExceptionHandler { exception in
            IDEUncaughtExceptionCapture.handle(exception)
        }
    }

    @MainActor
    static func uninstall() {
        store = nil
        guard isInstalled else { return }
        isInstalled = false
        NSSetUncaughtExceptionHandler(previousHandler)
        previousHandler = nil
    }

    private static func handle(_ exception: NSException) {
        if let store {
            store.write(IDEPendingCrash(
                type: exception.name.rawValue,
                value: IDETelemetryScrubber.scrub(exception.reason ?? ""),
                frames: IDETelemetryExceptions.frames(fromCallStackSymbols: exception.callStackSymbols),
                date: Date(),
                appVersion: appVersion,
                source: "NSException"
            ))
        }
        previousHandler?(exception)
    }
}

/// Receives the crash reports macOS keeps for Umbra (MetricKit delivers them on a later launch) and
/// hands them on as `IDEPendingCrash` values. Subscribed only while error tracking is on.
final class IDEMetricKitCrashSubscriber: NSObject, MXMetricManagerSubscriber {
    private let deliver: @Sendable ([IDEPendingCrash]) -> Void

    init(deliver: @escaping @Sendable ([IDEPendingCrash]) -> Void) {
        self.deliver = deliver
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let crashes = payloads.flatMap { payload in
            (payload.crashDiagnostics ?? []).map { Self.crash(from: $0, date: payload.timeStampEnd) }
        }
        guard !crashes.isEmpty else { return }
        deliver(crashes)
    }

    private static func crash(from diagnostic: MXCrashDiagnostic, date: Date) -> IDEPendingCrash {
        let signal = diagnostic.signal.map { IDETelemetryExceptions.signalName($0.int32Value) }
        var type = signal ?? "Crash"
        var details: [String] = []
        if let reason = diagnostic.exceptionReason {
            // The exception's name and class only: its composed message can hold data.
            type = reason.exceptionName.isEmpty ? type : reason.exceptionName
            if !reason.className.isEmpty { details.append(reason.className) }
        }
        if let signal, type != signal { details.append(signal) }
        if let exceptionType = diagnostic.exceptionType { details.append("exception type \(exceptionType.intValue)") }
        if let code = diagnostic.exceptionCode { details.append("code \(code.intValue)") }
        if let termination = diagnostic.terminationReason, !termination.isEmpty {
            details.append(IDETelemetryScrubber.scrub(termination))
        }
        return IDEPendingCrash(
            type: type,
            value: details.isEmpty ? "Umbra crashed" : details.joined(separator: ", "),
            frames: IDETelemetryExceptions.frames(fromMetricKitCallStackTree: diagnostic.callStackTree.jsonRepresentation()),
            date: date,
            appVersion: diagnostic.metaData.applicationBuildVersion,
            source: "MetricKit"
        )
    }
}
