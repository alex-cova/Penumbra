import Foundation

/// One `.http` request with `{{templates}}` still in place. `prepare` expands them, so a load run
/// can refresh `{{$uuid}}` and the other dynamic names on every send after a single parse.
struct HTTPRequestBlueprint: Sendable {
    enum Body: Equatable, Sendable {
        case none
        case text(String)
        case external(path: String)
    }

    var method: String
    var targetText: String
    var headers: [(name: String, value: String)]
    var body: Body
    var fileURL: URL?
    var fileVariables: [String: String]
    var options: HTTPRequestOptions
    var bindings: [HTTPResponseBinding]
    var tests: [HTTPResponseTest]
    var outputScope: String
    /// `# @name` of this request, if the file gave it one.
    var name: String?

    func prepare(
        globals: [String: String] = [:],
        namedResponses: [String: HTTPNamedResponse] = [:],
        now: Date = Date(),
        random: any HTTPRandomSource = SystemHTTPRandom(),
        historyFolder: URL? = nil
    ) throws -> HTTPPreparedRequest {
        let environment = HTTPTemplateEnvironment(
            fileVariables: fileVariables,
            globals: globals,
            namedResponses: namedResponses,
            now: now,
            random: random,
            historyFolder: historyFolder ?? HTTPSyntax.historyDirectory()
        )
        var method = self.method
        let normalizedTarget = try HTTPSyntax.expand(HTTPRequestParser.normalizeTargetURL(targetText), in: environment)
        var headers: [String: String] = [:]
        for header in self.headers {
            let expandedName = try HTTPSyntax.expand(header.name, in: environment)
            headers[expandedName] = try HTTPSyntax.expand(header.value, in: environment)
        }
        let body = try expandBody(environment: environment)
        let digest = HTTPSyntax.applyAuthorization(&headers)
        if method == "GRAPHQL" {
            method = "POST"
            if body != nil, !headers.keys.contains(where: { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers["Content-Type"] = "application/graphql"
            }
        }
        let lengthKeys = headers.keys.filter { $0.caseInsensitiveCompare("Content-Length") == .orderedSame }
        for key in lengthKeys {
            headers.removeValue(forKey: key)
        }
        if let body {
            headers["Content-Length"] = String(body.count)
        }

        let urlText = HTTPSyntax.encodedURL(normalizedTarget, autoEncode: options.autoEncodeURL)
        guard let url = try HTTPRequestParser.resolveURL(target: urlText, headers: headers) else {
            throw HTTPRequestParserError.invalidURL(normalizedTarget)
        }

        let output = try HTTPSyntax.output(in: outputScope, fileURL: fileURL, environment: environment)
        return HTTPPreparedRequest(
            method: method,
            url: url,
            headers: headers,
            body: body,
            options: options,
            bindings: bindings,
            tests: tests,
            output: output,
            digest: digest,
            name: name
        )
    }

    private func expandBody(environment: HTTPTemplateEnvironment) throws -> Data? {
        switch body {
        case .none:
            return nil
        case .text(let text):
            let expanded = try HTTPSyntax.expand(text, in: environment)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expanded.isEmpty else { return nil }
            return Data(expanded.utf8)
        case .external(let path):
            let expanded = try HTTPSyntax.expand(path, in: environment)
            return try HTTPRequestParser.loadExternalBody(expanded, fileURL: fileURL)
        }
    }
}
