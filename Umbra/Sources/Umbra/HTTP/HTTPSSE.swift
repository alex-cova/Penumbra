import Foundation

/// One dispatched Server-Sent Event. `data` joins multiple `data:` lines with newlines.
struct HTTPSSEEvent: Equatable, Sendable {
    var event: String?
    var id: String?
    var data: String
    var retry: Int?

    /// The text the response log appends when the event arrives.
    var logText: String {
        var lines: [String] = []
        if let event, !event.isEmpty {
            lines.append("event: \(event)")
        }
        if let id, !id.isEmpty {
            lines.append("id: \(id)")
        }
        if data.isEmpty {
            lines.append("data:")
        } else {
            for line in data.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("data: \(line)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Splits an event-stream into events. A blank line dispatches the event that was being built.
struct HTTPSSEParser: Sendable {
    private var event: String?
    private var id: String?
    private var dataLines: [String] = []
    private var retry: Int?
    private var sawField = false

    mutating func push(line: String) -> HTTPSSEEvent? {
        if line.isEmpty {
            return dispatch()
        }
        if line.hasPrefix(":") {
            return nil
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " {
                rest = rest.dropFirst()
            }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event":
            event = value
            sawField = true
        case "data":
            dataLines.append(value)
            sawField = true
        case "id":
            id = value
            sawField = true
        case "retry":
            retry = Int(value)
            sawField = true
        default:
            break
        }
        return nil
    }

    /// Dispatches a trailing event that never got its blank line, when the stream ends.
    mutating func finish() -> HTTPSSEEvent? {
        dispatch()
    }

    private mutating func dispatch() -> HTTPSSEEvent? {
        guard sawField else {
            reset()
            return nil
        }
        let dispatched = HTTPSSEEvent(
            event: event,
            id: id,
            data: dataLines.joined(separator: "\n"),
            retry: retry
        )
        reset()
        return dispatched
    }

    private mutating func reset() {
        event = nil
        dataLines = []
        retry = nil
        sawField = false
    }
}

enum HTTPSSE {
    static func isEventStream(_ response: HTTPURLResponse) -> Bool {
        isEventStream(contentType: response.value(forHTTPHeaderField: "Content-Type"))
    }

    static func isEventStream(contentType: String?) -> Bool {
        guard let contentType else { return false }
        return contentType.lowercased().contains("text/event-stream")
    }

    /// Splits a complete event-stream body. Used by tests and by a send that already has the bytes.
    static func events(in text: String) -> [HTTPSSEEvent] {
        var parser = HTTPSSEParser()
        var events: [HTTPSSEEvent] = []
        var current = ""
        for character in text {
            if character == "\n" {
                if current.hasSuffix("\r") {
                    current.removeLast()
                }
                if let event = parser.push(line: current) {
                    events.append(event)
                }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty, let event = parser.push(line: current) {
            events.append(event)
        }
        if let event = parser.finish() {
            events.append(event)
        }
        return events
    }
}
