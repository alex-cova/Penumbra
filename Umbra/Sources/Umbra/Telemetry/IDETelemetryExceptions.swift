import Darwin
import Foundation

/// One stack frame of an error event, in PostHog's "custom" frame format. Frames carry a function
/// symbol and the binary it is in, never a source path or a line of code.
struct IDETelemetryFrame: Sendable, Equatable, Codable {
    var function: String
    var module: String?
    var inApp: Bool
    var resolved: Bool

    var value: IDETelemetryValue {
        var frame: [String: IDETelemetryValue] = [
            "platform": "custom",
            "lang": "swift",
            "function": .string(function),
            "in_app": .bool(inApp),
            "resolved": .bool(resolved),
        ]
        if let module { frame["module"] = .string(module) }
        return .object(frame)
    }
}

/// A crash found after the fact: an uncaught exception written to disk as Umbra went down, or a
/// crash macOS reports through MetricKit on the next launch. Sent once, then deleted.
struct IDEPendingCrash: Sendable, Equatable, Codable {
    /// What crashed: an exception name (`NSRangeException`) or a signal (`SIGSEGV`).
    var type: String
    /// A short, scrubbed description.
    var value: String
    /// Innermost frame last, as PostHog expects.
    var frames: [IDETelemetryFrame]
    var date: Date
    var appVersion: String
    /// `NSException` or `MetricKit`.
    var source: String
}

/// Builds PostHog `$exception` events and turns the stacks Umbra can see into frames.
enum IDETelemetryExceptions {
    static let maximumFrames = 64

    enum Level: String, Sendable {
        case fatal
        case error
    }

    /// The properties of one `$exception` event.
    static func properties(
        type: String,
        value: String,
        frames: [IDETelemetryFrame],
        handled: Bool,
        level: Level,
        source: String
    ) -> [String: IDETelemetryValue] {
        var exception: [String: IDETelemetryValue] = [
            "type": .string(type),
            "value": .string(value),
            "mechanism": .object([
                "handled": .bool(handled),
                "synthetic": .bool(false),
                "type": .string(source),
            ]),
        ]
        if !frames.isEmpty {
            exception["stacktrace"] = .object([
                "type": "raw",
                "frames": .array(frames.map(\.value)),
            ])
        }
        return [
            "$exception_list": .array([.object(exception)]),
            "$exception_level": .string(level.rawValue),
            "error_source": .string(source),
        ]
    }

    // MARK: Thread.callStackSymbols

    /// Frames from `Thread.callStackSymbols` / `NSException.callStackSymbols`, innermost last.
    /// `dropping` skips that many innermost lines (the reporting code itself).
    static func frames(fromCallStackSymbols symbols: [String], dropping: Int = 0) -> [IDETelemetryFrame] {
        let parsed = symbols.dropFirst(dropping).compactMap(frame(fromSymbolLine:))
        return Array(parsed.prefix(maximumFrames).reversed())
    }

    /// One line of `callStackSymbols`:
    /// `12  Umbra   0x0000000100a1b2c4 $s5Umbra3fooyyF + 180`.
    static func frame(fromSymbolLine line: String) -> IDETelemetryFrame? {
        let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count >= 3,
              let addressIndex = tokens.indices.dropFirst(2).first(where: { tokens[$0].hasPrefix("0x") })
        else { return nil }
        let module = tokens[1..<addressIndex].joined(separator: " ")
        var symbolTokens = Array(tokens[(addressIndex + 1)...])
        if symbolTokens.count >= 2, symbolTokens[symbolTokens.count - 2] == "+", Int(symbolTokens.last!) != nil {
            symbolTokens.removeLast(2)
        }
        let symbol = symbolTokens.joined(separator: " ")
        let resolved = !symbol.isEmpty && symbol != "???" && symbol != "<redacted>"
        return IDETelemetryFrame(
            function: resolved ? demangled(symbol) : "\(module) \(tokens[addressIndex])",
            module: module.isEmpty ? nil : module,
            inApp: isInApp(module),
            resolved: resolved
        )
    }

    /// Umbra's own code: the app binary (the libraries are linked into it) and its helpers.
    static func isInApp(_ module: String) -> Bool {
        module.hasPrefix("Umbra") || module.hasPrefix("umbra")
    }

    /// A readable Swift name for a mangled symbol; anything else unchanged.
    static func demangled(_ symbol: String) -> String {
        guard symbol.hasPrefix("$s") || symbol.hasPrefix("_$s") || symbol.hasPrefix("$S") else { return symbol }
        return symbol.withCString { pointer -> String in
            guard let output = _umbraSwiftDemangle(pointer, strlen(pointer), nil, nil, 0) else { return symbol }
            defer { free(output) }
            return String(cString: output)
        }
    }

    // MARK: MetricKit

    /// Frames from `MXCallStackTree.jsonRepresentation()`: the crashed (attributed) thread, the
    /// crashing frame first in MetricKit's tree, returned innermost last. MetricKit frames are
    /// unsymbolicated: a binary name and an offset into its text segment.
    static func frames(fromMetricKitCallStackTree data: Data) -> [IDETelemetryFrame] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty
        else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        guard var current = (stack["callStackRootFrames"] as? [[String: Any]])?.first else { return [] }
        var frames: [IDETelemetryFrame] = []
        while frames.count < maximumFrames {
            let binary = current["binaryName"] as? String ?? "?"
            let offset = (current["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value ?? 0
            frames.append(IDETelemetryFrame(
                function: "\(binary) + 0x\(String(offset, radix: 16))",
                module: binary,
                inApp: isInApp(binary),
                resolved: false
            ))
            guard let next = (current["subFrames"] as? [[String: Any]])?.first else { break }
            current = next
        }
        return frames.reversed()
    }

    /// `SIGSEGV` for 11, and so on; `signal N` for any other.
    static func signalName(_ number: Int32) -> String {
        switch number {
        case SIGABRT: "SIGABRT"
        case SIGBUS: "SIGBUS"
        case SIGFPE: "SIGFPE"
        case SIGILL: "SIGILL"
        case SIGSEGV: "SIGSEGV"
        case SIGTRAP: "SIGTRAP"
        case SIGKILL: "SIGKILL"
        case SIGSYS: "SIGSYS"
        case SIGPIPE: "SIGPIPE"
        default: "signal \(number)"
        }
    }
}

/// The Swift runtime's demangler (exported by libswiftCore).
@_silgen_name("swift_demangle")
private func _umbraSwiftDemangle(
    _ mangledName: UnsafePointer<CChar>?,
    _ mangledNameLength: Int,
    _ outputBuffer: UnsafeMutablePointer<CChar>?,
    _ outputBufferSize: UnsafeMutablePointer<Int>?,
    _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?
