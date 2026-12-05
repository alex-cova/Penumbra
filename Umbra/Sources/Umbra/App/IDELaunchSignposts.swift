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
    }

    /// Runs `body` inside an interval named `name`.
    static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        defer { os_signpost(.end, log: log, name: name, signpostID: id) }
        return try body()
    }
}
