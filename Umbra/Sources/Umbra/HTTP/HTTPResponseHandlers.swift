import Foundation

/// One `client.assert(...)` inside a `client.test`.
struct HTTPResponseAssertion: Equatable, Sendable {
    var condition: HTTPAssertCondition
    var message: String?
    var source: String
}

/// `response.status === 200`, `response.body.field === "value"`, or `response.body.field`.
enum HTTPAssertCondition: Equatable, Sendable {
    case statusEquals(Int)
    case bodyEquals(path: String?, expected: String)
    case bodyTruthy(path: String?)
}

/// `client.test("label", function() { ... })`.
struct HTTPResponseTest: Equatable, Sendable {
    var label: String
    var assertions: [HTTPResponseAssertion]
}

/// The `> {% %}` subset Umbra runs: `client.global.set` and `client.test` / `client.assert`.
/// JavaScriptCore is not used.
enum HTTPResponseHandlers {
    struct Parse: Equatable, Sendable {
        var bindings: [HTTPResponseBinding]
        var tests: [HTTPResponseTest]
    }

    struct Outcome: Equatable, Sendable {
        var notes: [String]
        var errors: [String]
        var failed: Bool { !errors.isEmpty }
    }

    static func parse(in scope: String) -> Parse {
        Parse(bindings: parseBindings(in: scope), tests: parseTests(in: scope))
    }

    /// Runs each test against the response. Values stay out of the notes.
    static func evaluate(tests: [HTTPResponseTest], statusCode: Int, data: Data) -> Outcome {
        var notes: [String] = []
        var errors: [String] = []
        for test in tests {
            var testFailed = false
            if test.assertions.isEmpty {
                errors.append("Failed \(test.label): no assertions")
                continue
            }
            for assertion in test.assertions {
                if holds(assertion.condition, statusCode: statusCode, data: data) {
                    continue
                }
                testFailed = true
                let detail = assertion.message?.isEmpty == false ? assertion.message! : assertion.source
                errors.append("Failed \(test.label): \(detail)")
            }
            if !testFailed {
                notes.append("Passed \(test.label)")
            }
        }
        return Outcome(notes: notes, errors: errors)
    }

    static func scriptBlocks(in scope: String) -> [String] {
        var blocks: [String] = []
        var search = scope.startIndex
        while search < scope.endIndex {
            guard let open = nextScriptOpen(in: scope, from: search) else { break }
            let contentStart = open.upperBound
            guard let close = scope.range(of: "%}", range: contentStart..<scope.endIndex) else {
                blocks.append(String(scope[contentStart...]))
                break
            }
            blocks.append(String(scope[contentStart..<close.lowerBound]))
            search = close.upperBound
        }
        return blocks
    }

    private static func nextScriptOpen(in scope: String, from start: String.Index) -> Range<String.Index>? {
        let spaced = scope.range(of: "> {%", range: start..<scope.endIndex)
        let tight = scope.range(of: ">{%", range: start..<scope.endIndex)
        switch (spaced, tight) {
        case let (left?, right?):
            return left.lowerBound <= right.lowerBound ? left : right
        case let (left?, nil):
            return left
        case let (nil, right?):
            return right
        case (nil, nil):
            return nil
        }
    }

    private static func parseBindings(in scope: String) -> [HTTPResponseBinding] {
        let ns = scope as NSString
        return bindingExpression.matches(in: scope, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let name = ns.substring(with: match.range(at: 1))
            guard !name.isEmpty else { return nil }
            let pathRange = match.range(at: 2)
            let path = pathRange.location == NSNotFound ? nil : ns.substring(with: pathRange)
            return HTTPResponseBinding(name: name, jsonPath: path)
        }
    }

    private static func parseTests(in scope: String) -> [HTTPResponseTest] {
        let source = scriptBlocks(in: scope).joined(separator: "\n")
        let ns = source as NSString
        return testExpression.matches(in: source, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let label = ns.substring(with: match.range(at: 1))
            guard !label.isEmpty else { return nil }
            let body = ns.substring(with: match.range(at: 2))
            return HTTPResponseTest(label: label, assertions: parseAssertions(in: body))
        }
    }

    private static func parseAssertions(in body: String) -> [HTTPResponseAssertion] {
        let ns = body as NSString
        return assertExpression.matches(in: body, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let source = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let condition = parseCondition(source) else { return nil }
            let messageRange = match.range(at: 2)
            let message = messageRange.location == NSNotFound ? nil : ns.substring(with: messageRange)
            return HTTPResponseAssertion(condition: condition, message: message, source: source)
        }
    }

    static func parseCondition(_ text: String) -> HTTPAssertCondition? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("response.status") {
            let rest = trimmed.dropFirst("response.status".count).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("===") else { return nil }
            let value = rest.dropFirst(3).trimmingCharacters(in: .whitespaces)
            guard let status = Int(value) else { return nil }
            return .statusEquals(status)
        }
        guard trimmed.hasPrefix("response.body") else { return nil }
        var rest = String(trimmed.dropFirst("response.body".count))
        var path: String?
        if rest.hasPrefix(".") {
            rest.removeFirst()
            if let equals = rest.range(of: "===") {
                path = String(rest[..<equals.lowerBound]).trimmingCharacters(in: .whitespaces)
                rest = String(rest[equals.lowerBound...])
            } else {
                path = rest.trimmingCharacters(in: .whitespaces)
                rest = ""
            }
            guard let path, isJSONPath(path) else { return nil }
        }
        let remaining = rest.trimmingCharacters(in: .whitespaces)
        if remaining.isEmpty {
            return .bodyTruthy(path: path)
        }
        guard remaining.hasPrefix("===") else { return nil }
        let value = remaining.dropFirst(3).trimmingCharacters(in: .whitespaces)
        guard let expected = quotedString(value) else { return nil }
        return .bodyEquals(path: path, expected: expected)
    }

    private static func holds(_ condition: HTTPAssertCondition, statusCode: Int, data: Data) -> Bool {
        switch condition {
        case .statusEquals(let expected):
            return statusCode == expected
        case .bodyEquals(let path, let expected):
            guard let value = HTTPResponseValues.jsonValue(in: data, path: path) as? String else {
                return false
            }
            return value == expected
        case .bodyTruthy(let path):
            return HTTPResponseValues.isTruthy(HTTPResponseValues.jsonValue(in: data, path: path))
        }
    }

    private static func isJSONPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return path.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            guard let first = part.first, first == "_" || first.isLetter else { return false }
            return part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }
    }

    private static func quotedString(_ text: String) -> String? {
        guard text.count >= 2 else { return nil }
        let quote = text.first!
        guard quote == "\"" || quote == "'", text.last == quote else { return nil }
        return String(text.dropFirst().dropLast())
    }

    private static let bindingExpression: NSRegularExpression = {
        do {
            return try NSRegularExpression(
                pattern: #"client\.global\.set\(\s*"([^"]+)"\s*,\s*response\.body(?:\.([A-Za-z0-9_.]+))?\s*\)"#
            )
        } catch {
            preconditionFailure("Invalid HTTP response-handler pattern")
        }
    }()

    private static let testExpression: NSRegularExpression = {
        do {
            return try NSRegularExpression(
                pattern: #"client\.test\(\s*"([^"]+)"\s*,\s*(?:function\s*\(\s*\)|\(\s*\)\s*=>)\s*\{([\s\S]*?)\}\s*\)"#
            )
        } catch {
            preconditionFailure("Invalid HTTP test-handler pattern")
        }
    }()

    private static let assertExpression: NSRegularExpression = {
        do {
            return try NSRegularExpression(
                pattern: #"client\.assert\(\s*([^,\)]+?)\s*(?:,\s*"([^"]*)")?\s*\)"#
            )
        } catch {
            preconditionFailure("Invalid HTTP assert-handler pattern")
        }
    }()
}
