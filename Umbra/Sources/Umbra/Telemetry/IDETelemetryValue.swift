import Foundation

/// A property value PostHog accepts. Every telemetry property is one of these, so nothing that is
/// not plainly a string, number, flag or a list or map of them can reach an event.
enum IDETelemetryValue: Sendable, Equatable, Encodable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([IDETelemetryValue])
    case object([String: IDETelemetryValue])
    case null

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [IDETelemetryValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: IDETelemetryValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

extension IDETelemetryValue: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self = .string(value) }
}

extension IDETelemetryValue: ExpressibleByIntegerLiteral {
    init(integerLiteral value: Int) { self = .int(value) }
}

extension IDETelemetryValue: ExpressibleByBooleanLiteral {
    init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension IDETelemetryValue: ExpressibleByFloatLiteral {
    init(floatLiteral value: Double) { self = .double(value) }
}

/// One event waiting to go to PostHog.
struct IDETelemetryEvent: Sendable, Equatable {
    /// Analytics events are dropped when analytics is turned off; error events when error tracking is.
    enum Kind: Sendable, Equatable {
        case analytics
        case error
    }

    let uuid: UUID
    let kind: Kind
    let name: String
    let timestamp: Date
    let properties: [String: IDETelemetryValue]

    init(
        kind: Kind,
        name: String,
        properties: [String: IDETelemetryValue],
        timestamp: Date = Date(),
        uuid: UUID = UUID()
    ) {
        self.uuid = uuid
        self.kind = kind
        self.name = name
        self.timestamp = timestamp
        self.properties = properties
    }
}
