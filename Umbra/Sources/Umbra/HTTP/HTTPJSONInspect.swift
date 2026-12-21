import Foundation

/// A JSON path and value under a click in the response log.
struct HTTPJSONHit: Equatable, Sendable {
    var path: String
    var value: String
}

/// The two bodies Compare with Previous opens in the diff viewer.
struct HTTPResponseComparePair: Equatable, Sendable {
    var previous: String
    var current: String
    var previousTitle: String
    var currentTitle: String
}

/// Path walking for a click in a JSON body. Paths look like `$.user.id` and `$.items[0]`.
enum HTTPJSONInspect {
    /// The path and value at `utf16Offset` in `text`. Nil when the offset is outside a token.
    static func hit(in text: String, utf16Offset: Int) -> HTTPJSONHit? {
        var scanner = Scanner(text: text)
        guard scanner.parseValue(path: "$") != nil else { return nil }
        scanner.skipWhitespace()
        guard scanner.isAtEnd else { return nil }
        let containing = scanner.hits.filter {
            NSLocationInRange(utf16Offset, $0.range)
                || (utf16Offset == NSMaxRange($0.range) && $0.range.length > 0)
        }
        return containing.min { $0.range.length < $1.range.length }?.hit
    }

    /// The body after the blank line that follows the response headers.
    static func bodyText(in responseText: String) -> String? {
        let normalized = responseText.replacing("\r\n", with: "\n")
        guard let range = normalized.range(of: "\n\n") else { return nil }
        let body = String(normalized[range.upperBound...])
        return body.isEmpty ? nil : body
    }

    /// Click offset in the rendered log, mapped onto the last JSON body.
    static func hit(inLog lines: [HTTPResponseLog.Line], utf16Offset: Int) -> HTTPJSONHit? {
        var cursor = 0
        var lastBody: (start: Int, text: String)?
        for (index, line) in lines.enumerated() {
            let text = line.text
            let length = (text as NSString).length
            if case .response = line, let body = bodyText(in: text), isJSON(body) {
                let bodyStartInLine = length - (body as NSString).length
                lastBody = (cursor + bodyStartInLine, body)
            }
            cursor += length
            if index < lines.count - 1 {
                cursor += 1
            }
        }
        guard let lastBody else { return nil }
        let local = utf16Offset - lastBody.start
        guard local >= 0, local <= (lastBody.text as NSString).length else { return nil }
        return hit(in: lastBody.text, utf16Offset: local)
    }

    static func isJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil
    }

    /// Pretty JSON when the body parses, otherwise the UTF-8 text.
    static func compareText(_ data: Data?) -> String? {
        guard let data else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data),
           JSONSerialization.isValidJSONObject(object),
           let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: pretty, encoding: .utf8) {
            return text
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private struct Scanner {
        let ns: NSString
        var index = 0
        var hits: [(range: NSRange, hit: HTTPJSONHit)] = []

        init(text: String) {
            ns = text as NSString
        }

        var isAtEnd: Bool { index >= ns.length }

        mutating func skipWhitespace() {
            while index < ns.length {
                let unit = ns.character(at: index)
                if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                    index += 1
                } else {
                    break
                }
            }
        }

        mutating func parseValue(path: String) -> Any? {
            skipWhitespace()
            guard index < ns.length else { return nil }
            let start = index
            let unit = ns.character(at: index)
            let value: Any?
            switch unit {
            case 0x7B: value = parseObject(path: path)
            case 0x5B: value = parseArray(path: path)
            case 0x22: value = parseString()
            case 0x74: value = parseLiteral("true", true)
            case 0x66: value = parseLiteral("false", false)
            case 0x6E: value = parseLiteral("null", NSNull())
            default: value = parseNumber()
            }
            guard let value else { return nil }
            let range = NSRange(location: start, length: index - start)
            hits.append((range, HTTPJSONHit(path: path, value: display(value, in: range))))
            return value
        }

        private mutating func parseObject(path: String) -> [String: Any]? {
            guard consume(0x7B) else { return nil }
            var object: [String: Any] = [:]
            skipWhitespace()
            if consume(0x7D) { return object }
            while true {
                skipWhitespace()
                let keyStart = index
                guard let key = parseString() else { return nil }
                let keyRange = NSRange(location: keyStart, length: index - keyStart)
                let child = childPath(path, key: key)
                hits.append((keyRange, HTTPJSONHit(path: child, value: key)))
                skipWhitespace()
                guard consume(0x3A) else { return nil }
                guard let value = parseValue(path: child) else { return nil }
                object[key] = value
                skipWhitespace()
                if consume(0x7D) { return object }
                guard consume(0x2C) else { return nil }
            }
        }

        private mutating func parseArray(path: String) -> [Any]? {
            guard consume(0x5B) else { return nil }
            var array: [Any] = []
            skipWhitespace()
            if consume(0x5D) { return array }
            var offset = 0
            while true {
                guard let value = parseValue(path: "\(path)[\(offset)]") else { return nil }
                array.append(value)
                offset += 1
                skipWhitespace()
                if consume(0x5D) { return array }
                guard consume(0x2C) else { return nil }
            }
        }

        private mutating func parseString() -> String? {
            guard consume(0x22) else { return nil }
            var units: [unichar] = []
            while index < ns.length {
                let unit = ns.character(at: index)
                index += 1
                if unit == 0x22 {
                    return String(utf16CodeUnits: units, count: units.count)
                }
                if unit == 0x5C {
                    guard index < ns.length else { return nil }
                    let escaped = ns.character(at: index)
                    index += 1
                    switch escaped {
                    case 0x22, 0x5C, 0x2F: units.append(escaped)
                    case 0x62: units.append(0x08)
                    case 0x66: units.append(0x0C)
                    case 0x6E: units.append(0x0A)
                    case 0x72: units.append(0x0D)
                    case 0x74: units.append(0x09)
                    case 0x75:
                        guard index + 4 <= ns.length else { return nil }
                        let hex = ns.substring(with: NSRange(location: index, length: 4))
                        guard let value = UInt32(hex, radix: 16), value <= 0xFFFF else { return nil }
                        units.append(unichar(value))
                        index += 4
                    default:
                        return nil
                    }
                } else {
                    units.append(unit)
                }
            }
            return nil
        }

        private mutating func parseNumber() -> NSNumber? {
            let start = index
            if peek(0x2D) { index += 1 }
            guard parseDigits() else { return nil }
            if peek(0x2E) {
                index += 1
                guard parseDigits() else { return nil }
            }
            if peek(0x65) || peek(0x45) {
                index += 1
                if peek(0x2B) || peek(0x2D) { index += 1 }
                guard parseDigits() else { return nil }
            }
            let text = ns.substring(with: NSRange(location: start, length: index - start))
            guard let value = Double(text) else { return nil }
            return NSNumber(value: value)
        }

        private mutating func parseDigits() -> Bool {
            let start = index
            while index < ns.length {
                let unit = ns.character(at: index)
                guard unit >= 0x30, unit <= 0x39 else { break }
                index += 1
            }
            return index > start
        }

        private mutating func parseLiteral(_ literal: String, _ value: Any) -> Any? {
            let length = (literal as NSString).length
            guard index + length <= ns.length,
                  ns.substring(with: NSRange(location: index, length: length)) == literal else {
                return nil
            }
            index += length
            return value
        }

        private mutating func consume(_ unit: unichar) -> Bool {
            skipWhitespace()
            guard peek(unit) else { return false }
            index += 1
            return true
        }

        private func peek(_ unit: unichar) -> Bool {
            index < ns.length && ns.character(at: index) == unit
        }

        private func childPath(_ path: String, key: String) -> String {
            if key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                return "\(path).\(key)"
            }
            let escaped = key.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
            return "\(path)[\"\(escaped)\"]"
        }

        private func display(_ value: Any, in range: NSRange) -> String {
            if let string = value as? String { return string }
            if value is NSNull { return "null" }
            if let flag = value as? Bool { return flag ? "true" : "false" }
            return ns.substring(with: range)
        }
    }
}
