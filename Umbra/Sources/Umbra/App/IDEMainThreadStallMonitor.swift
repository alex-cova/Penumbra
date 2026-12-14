import Foundation
import os

/// Opt-in: reports every time the main thread stops answering for longer than a threshold, so a
/// freeze after opening a project shows up as a log line and an Instruments interval instead of a
/// beach ball nobody measured.
///
/// Turn it on with `--stall-monitor` on the command line, `UMBRA_STALL_MONITOR=1` in the
/// environment, or `defaults write <bundle id> umbra.debug.stallMonitor -bool YES`; a millisecond
/// threshold can follow the flag (`--stall-monitor 100`, default 250). Then:
///
///     log stream --predicate 'subsystem == "com.umbra.performance"'
///
/// Each stall is logged with its length and the last launch signpost before it
/// (`IDELaunchSignposts`: `applyProjectRoot`, `sessionFilesRestored`…), and drawn as a
/// `mainThreadStall` interval (subsystem `com.umbra.performance`) beside the launch points in
/// Instruments. It only watches: it never samples or symbolicates the main thread, so it does not
/// change what it measures. Off, it costs nothing; on, one background thread wakes every 50 ms.
final class IDEMainThreadStallMonitor: @unchecked Sendable {
    static let shared = IDEMainThreadStallMonitor()

    private let logger = Logger(subsystem: "com.umbra.performance", category: "stalls")
    private let signposts = OSLog(subsystem: "com.umbra.performance", category: .pointsOfInterest)
    private let lock = NSLock()
    private var thread: Thread?

    /// The threshold asked for on the command line or in the environment, or nil when off.
    static var requestedThreshold: Duration? {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--stall-monitor") {
            if index + 1 < arguments.count, let milliseconds = Int(arguments[index + 1]), milliseconds > 0 {
                return .milliseconds(milliseconds)
            }
            return defaultThreshold
        }
        if let value = ProcessInfo.processInfo.environment["UMBRA_STALL_MONITOR"], !value.isEmpty, value != "0" {
            if let milliseconds = Int(value), milliseconds > 1 { return .milliseconds(milliseconds) }
            return defaultThreshold
        }
        if UserDefaults.standard.bool(forKey: "umbra.debug.stallMonitor") {
            return defaultThreshold
        }
        return nil
    }

    static let defaultThreshold: Duration = .milliseconds(250)

    /// Starts watching when it was asked for. Safe to call more than once.
    func startIfRequested() {
        guard let threshold = Self.requestedThreshold else { return }
        start(threshold: threshold)
    }

    func start(threshold: Duration) {
        lock.lock()
        defer { lock.unlock() }
        guard thread == nil else { return }
        let components = threshold.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        let thread = Thread { [self] in watch(thresholdSeconds: max(seconds, 0.01)) }
        thread.name = "com.umbra.stall-monitor"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        logger.notice("Watching the main thread for stalls over \(Int(seconds * 1000)) ms")
    }

    private func watch(thresholdSeconds: Double) {
        while true {
            let sent = DispatchTime.now().uptimeNanoseconds
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { answered.signal() }
            if answered.wait(timeout: .now() + thresholdSeconds) == .timedOut {
                let id = OSSignpostID(log: signposts)
                os_signpost(.begin, log: signposts, name: "mainThreadStall", signpostID: id)
                answered.wait()
                os_signpost(.end, log: signposts, name: "mainThreadStall", signpostID: id)
                let milliseconds = Int(Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000)
                let after = IDELaunchSignposts.lastEventDescription
                logger.warning("Main thread stalled for \(milliseconds) ms (last launch point: \(after, privacy: .public))")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}
