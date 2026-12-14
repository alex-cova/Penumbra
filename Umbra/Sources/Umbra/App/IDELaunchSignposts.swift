import Foundation
import os

/// Points on the launch path, visible in Instruments (os_signpost, subsystem `com.umbra.launch`)
/// and in `log stream --signpost`. Events cost nothing measurable when nobody is recording.
/// Add a point here rather than printing timings: a profile of a cold launch shows where they sit
/// relative to the rest of the process.
enum IDELaunchSignposts {
    static let log = OSLog(subsystem: "com.umbra.launch", category: .pointsOfInterest)

    static func event(_ name: StaticString) {
        os_signpost(.event, log: log, name: name)
        lastEvent.withLock { $0 = (name, DispatchTime.now().uptimeNanoseconds) }
    }

    /// The most recent point and when it fired, for `IDEMainThreadStallMonitor`'s log lines.
    private static let lastEvent = OSAllocatedUnfairLock<(name: StaticString, uptime: UInt64)?>(initialState: nil)

    /// "applyProjectRoot, 1834 ms ago", or "none".
    static var lastEventDescription: String {
        guard let last = lastEvent.withLock({ $0 }) else { return "none" }
        let elapsed = (DispatchTime.now().uptimeNanoseconds &- last.uptime) / 1_000_000
        return "\(last.name), \(elapsed) ms ago"
    }

    /// Runs `body` inside an interval named `name`.
    static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        defer { os_signpost(.end, log: log, name: name, signpostID: id) }
        return try body()
    }
}
