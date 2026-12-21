import Foundation

struct IDEHTTPBenchmarkForm: Codable, Equatable {
    private static let defaults = HTTPBenchmarkOptions.default
    var connections = String(defaults.connections)
    var duration = String(Int(defaults.duration))
    var minutes = false
    var limit = String(defaults.requestLimit)
    var timeout = String(Int(defaults.timeout))
    var warmup = String(defaults.warmupSeconds)
    var requests = String(defaults.warmupRequests)
    var ramp = String(defaults.rampSeconds)

    var seconds: Int? {
        guard let number = Double(duration.replacingOccurrences(of: ",", with: ".")) else { return nil }
        let value = minutes ? number * 60 : number
        guard value >= 1, value <= 60 else { return nil }
        return Int(value.rounded())
    }

    mutating func setSeconds(_ value: Int) {
        duration = minutes
            ? (Double(value) / 60).formatted(.number.locale(Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...4)))
            : String(value)
    }

    mutating func useMinutes(_ enabled: Bool) {
        let value = seconds
        minutes = enabled
        if let value { setSeconds(value) }
    }

    var options: HTTPBenchmarkOptions? {
        guard let connections = Int(connections), let seconds, let limit = Int(limit),
              let timeout = Int(timeout), let warmup = Int(warmup),
              let requests = Int(requests), let ramp = Int(ramp) else { return nil }
        let options = HTTPBenchmarkOptions(
            connections: connections, duration: Double(seconds), requestLimit: limit,
            timeout: Double(timeout), warmupSeconds: warmup, warmupRequests: requests, rampSeconds: ramp
        )
        guard HTTPLoadLimits.timeoutSeconds.contains(timeout) else { return nil }
        return options == options.clamped() ? options : nil
    }
}
