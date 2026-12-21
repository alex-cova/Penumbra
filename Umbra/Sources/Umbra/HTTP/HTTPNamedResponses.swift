import Foundation

/// One named request's last response, kept in memory for `{{name.response.*}}`.
struct HTTPNamedResponse: Equatable, Sendable {
    var statusCode: Int
    var headers: [String: String]
    var body: Data
}

/// Named responses for one window. Values are never written to the log.
final class HTTPNamedResponseStore: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String: HTTPNamedResponse] = [:]

    func snapshot() -> [String: HTTPNamedResponse] {
        lock.lock()
        defer { lock.unlock() }
        return responses
    }

    func set(_ name: String, _ response: HTTPNamedResponse) {
        lock.lock()
        responses[name] = response
        lock.unlock()
    }

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return responses.keys.sorted()
    }
}

enum HTTPNamedResponses {
    /// `# @name login` (and `//`) applies to the next request line.
    static func namesByLine(in text: String) -> [Int: String] {
        var pending: String?
        var result: [Int: String] = [:]
        for (index, line) in lines(of: text).enumerated() {
            if let name = requestName(on: line) {
                pending = name
                continue
            }
            if HTTPSyntax.isRequestLine(line) {
                if let pending {
                    result[index + 1] = pending
                }
                pending = nil
            }
        }
        return result
    }

    static func names(in text: String) -> [String] {
        Array(Set(namesByLine(in: text).values)).sorted()
    }

    static func record(
        name: String?,
        response: HTTPURLResponse,
        data: Data,
        in store: HTTPNamedResponseStore
    ) {
        guard let name, !name.isEmpty else { return }
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        store.set(name, HTTPNamedResponse(statusCode: response.statusCode, headers: headers, body: data))
    }

    /// `login.response.status`, `login.response.body`, `login.response.body.token`,
    /// `login.response.headers.Location`. Nil when the expression is not a response path.
    static func value(for expression: String, in responses: [String: HTTPNamedResponse]) -> String? {
        guard let path = parse(expression) else { return nil }
        guard let response = responses[path.name] else { return nil }
        switch path.field {
        case .status:
            return String(response.statusCode)
        case .body(let jsonPath):
            return HTTPResponseValues.string(in: response.body, path: jsonPath)
        case .header(let header):
            return response.headers.first { $0.key.caseInsensitiveCompare(header) == .orderedSame }?.value
        }
    }

    static func isResponseExpression(_ expression: String) -> Bool {
        parse(expression) != nil
    }

    /// Paths offered in `{{ }}`. Body values stay out of the preview.
    static func completionItems(
        fileNames: [String],
        stored: [String: HTTPNamedResponse]
    ) -> [(name: String, detail: String)] {
        var names = Set(fileNames)
        names.formUnion(stored.keys)
        var items: [(name: String, detail: String)] = []
        for name in names.sorted() {
            items.append(("\(name).response.status", "named response"))
            items.append(("\(name).response.body", "named response"))
            items.append(("\(name).response.headers", "named response"))
            if let response = stored[name] {
                if let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] {
                    for key in object.keys.sorted() {
                        items.append(("\(name).response.body.\(key)", "named response"))
                    }
                }
                for header in response.headers.keys.sorted() {
                    items.append(("\(name).response.headers.\(header)", "named response"))
                }
            }
        }
        return items
    }

    private enum Field {
        case status
        case body(String?)
        case header(String)
    }

    private static func parse(_ expression: String) -> (name: String, field: Field)? {
        let parts = expression.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, isRequestName(parts[0]), parts[1] == "response" else { return nil }
        switch parts[2] {
        case "status":
            guard parts.count == 3 else { return nil }
            return (parts[0], .status)
        case "body":
            let path = parts.count > 3 ? parts.dropFirst(3).joined(separator: ".") : nil
            return (parts[0], .body(path))
        case "headers":
            guard parts.count >= 4 else { return nil }
            return (parts[0], .header(parts.dropFirst(3).joined(separator: ".")))
        default:
            return nil
        }
    }

    static func requestName(on line: String) -> String? {
        var text = line.drop(while: { $0 == " " || $0 == "\t" })
        if text.hasPrefix("//") {
            text = text.dropFirst(2)
        } else if text.hasPrefix("#") {
            text = text.dropFirst()
        } else {
            return nil
        }
        text = text.drop(while: { $0 == " " || $0 == "\t" })
        guard text.hasPrefix("@name") else { return nil }
        let rest = text.dropFirst(5)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let name = rest.trimmingCharacters(in: .whitespaces)
        guard isRequestName(name) else { return nil }
        return name
    }

    private static func isRequestName(_ name: String) -> Bool {
        guard let first = name.first, first == "_" || first.isLetter else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private static func lines(of text: String) -> [String] {
        text
            .replacing("\r\n", with: "\n")
            .replacing("\r", with: "\n")
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
    }
}

/// One send kept in the window's response history. Separate from the on-disk HTTPHistory folder.
struct HTTPSendHistoryEntry: Identifiable, Sendable {
    var id: UUID
    var date: Date
    var method: String
    var url: String
    var statusCode: Int?
    var duration: TimeInterval
    var lines: [HTTPResponseLog.Line]
    var prepared: HTTPPreparedRequest?
    var response: HTTPURLResponse?
    var data: Data?
    /// The `>>` or auto-saved body written for this send, if any.
    var savedFile: URL?

    var title: String {
        let status = statusCode.map(String.init) ?? "—"
        return "\(method) \(url)  \(status)"
    }
}
