import Foundation

extension DAPValue {
    /// The value of an element of a number array, such as `hitBreakpointIds`.
    var intValue: Int? {
        switch self {
        case .int(let value): value
        case .double(let value): Int(value)
        default: nil
        }
    }
}

/// A line breakpoint as a DAP adapter is asked for it. An integer literal is a plain stop on that line.
struct DAPLineBreakpoint: Equatable, Sendable, ExpressibleByIntegerLiteral {
    /// The adapter a request is written for; they disagree about how a hit count is spelled.
    enum Adapter: Sendable {
        case lldb
        case javaScript
    }

    var id = UUID()
    var line: Int
    var condition: String?
    /// Stop on the nth hit, once, as the Java debugger's pass count does.
    var hitCount: Int?
    /// Writes "Breakpoint reached at …" on each hit.
    var logsHit = false
    var logExpression: String?
    var suspends = true
    var removeOnceHit = false

    init(integerLiteral line: Int) {
        self.line = line
    }

    init(_ breakpoint: JavaBreakpoint) {
        id = breakpoint.id
        line = breakpoint.line
        condition = breakpoint.activeCondition
        hitCount = breakpoint.passCount
        logsHit = breakpoint.logMessage
        logExpression = breakpoint.activeLogExpression
        suspends = breakpoint.suspendPolicy != .none
        removeOnceHit = breakpoint.removeOnceHit
    }

    func hitNote(path: String) -> String {
        "Breakpoint reached at \((path as NSString).lastPathComponent):\(line)"
    }

    /// The `SourceBreakpoint` to send, or nil when it would neither stop nor log. A breakpoint that
    /// does not suspend is a DAP log point, where `{expression}` is evaluated by the adapter; one
    /// that does is logged by the session when it stops.
    func request(path: String, adapter: Adapter) -> [String: Any]? {
        var fields: [String: Any] = ["line": line]
        if let condition { fields["condition"] = condition }
        if let hitCount { fields["hitCondition"] = adapter == .lldb ? "\(hitCount)" : "== \(hitCount)" }
        if !suspends {
            let parts = [logsHit ? hitNote(path: path) : nil, logExpression.map { "{\($0)}" }].compactMap(\.self)
            guard !parts.isEmpty else { return nil }
            fields["logMessage"] = parts.joined(separator: ": ")
        }
        return fields
    }
}
