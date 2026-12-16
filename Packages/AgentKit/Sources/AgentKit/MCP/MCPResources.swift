import Foundation

/// A resource a server offers. Everything here is the server's own text.
public struct MCPResourceInfo: Sendable, Equatable {
    public var uri: String
    public var name: String
    public var description: String
    public var mimeType: String?

    public init(uri: String, name: String, description: String = "", mimeType: String? = nil) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }
}

public struct MCPPromptArgument: Sendable, Equatable {
    public var name: String
    public var description: String
    public var isRequired: Bool

    public init(name: String, description: String = "", isRequired: Bool = false) {
        self.name = name
        self.description = description
        self.isRequired = isRequired
    }
}

/// A prompt template a server offers, for the user to run.
public struct MCPPromptInfo: Sendable, Equatable {
    public var name: String
    public var description: String
    public var arguments: [MCPPromptArgument]

    public init(name: String, description: String = "", arguments: [MCPPromptArgument] = []) {
        self.name = name
        self.description = description
        self.arguments = arguments
    }
}

/// What reading a resource gave, as text.
public struct MCPResourceContents: Sendable, Equatable {
    public var text: String
    public var isTruncated: Bool

    public init(text: String, isTruncated: Bool = false) {
        self.text = text
        self.isTruncated = isTruncated
    }
}

public struct MCPPromptMessage: Sendable, Equatable {
    public enum Role: Sendable, Equatable { case user, assistant }
    public var role: Role
    public var text: String
    /// Set when the text is a resource the server embedded rather than the prompt's own words.
    public var resourceURI: String?

    public init(role: Role, text: String, resourceURI: String? = nil) {
        self.role = role
        self.text = text
        self.resourceURI = resourceURI
    }
}

public struct MCPPromptMessages: Sendable, Equatable {
    public var messages: [MCPPromptMessage]
    public var isTruncated: Bool

    public init(messages: [MCPPromptMessage], isTruncated: Bool = false) {
        self.messages = messages
        self.isTruncated = isTruncated
    }
}

/// Which of a server's lists a `list_changed` notification is about.
public enum MCPListKind: String, Sendable, Hashable, CaseIterable {
    case tools, resources, prompts

    var notification: String { "notifications/\(rawValue)/list_changed" }
}

extension MCPClient {
    static let maxResources = 500
    static let maxPrompts = 200
    static let maxResourceBytes = 256 * 1_024
    static let maxPromptBytes = 64 * 1_024
    static let maxURILength = 2_048

    public func listResources(timeout: Duration = .seconds(20)) async throws -> [MCPResourceInfo] {
        guard offersResources else {
            return []
        }
        return try await pages(PageQuery(
            method: "resources/list", key: "resources", limit: Self.maxResources, timeout: timeout, what: "its resource list"
        )) { item in
            guard let uri = item["uri"]?.stringValue, !uri.isEmpty, uri.count <= Self.maxURILength,
                  !uri.contains(where: \.isNewline)
            else { return nil }
            return MCPResourceInfo(
                uri: uri, name: Self.label(item["title"]?.stringValue ?? item["name"]?.stringValue ?? uri),
                description: Self.describe(item["description"]?.stringValue), mimeType: item["mimeType"]?.stringValue.map(Self.label))
        }
    }

    public func listPrompts(timeout: Duration = .seconds(20)) async throws -> [MCPPromptInfo] {
        guard offersPrompts else {
            return []
        }
        return try await pages(PageQuery(
            method: "prompts/list", key: "prompts", limit: Self.maxPrompts, timeout: timeout, what: "its prompt list"
        )) { item in
            guard let name = item["name"]?.stringValue, !name.isEmpty, name.count <= 200 else {
                return nil
            }
            let arguments: [MCPPromptArgument] = (item["arguments"]?.arrayValue ?? []).prefix(32).compactMap { argument in
                guard let name = argument["name"]?.stringValue, !name.isEmpty, name.count <= 200 else {
                    return nil
                }
                return MCPPromptArgument(
                    name: name, description: Self.describe(argument["description"]?.stringValue),
                    isRequired: argument["required"]?.boolValue ?? false)
            }
            return MCPPromptInfo(name: name, description: Self.describe(item["description"]?.stringValue), arguments: arguments)
        }
    }

    public func readResource(uri: String, timeout: Duration) async throws -> MCPResourceContents {
        let result = try await call("resources/read", ["uri": .string(uri)], timeout: timeout, what: "a resource")
        let contents = result["contents"]?.arrayValue ?? []
        let parts: [String] = contents.compactMap { content in
            let part: String
            if let text = content["text"]?.stringValue {
                part = text
            } else if content["blob"] != nil {
                part = "[binary content (\(content["mimeType"]?.stringValue ?? "unknown type")) not shown]"
            } else {
                return nil
            }
            guard contents.count > 1, let uri = content["uri"]?.stringValue else {
                return part
            }
            return "[\(Self.label(uri))]\n\(part)"
        }
        let (text, cut) = Self.cut(parts.joined(separator: "\n"), toBytes: Self.maxResourceBytes)
        return MCPResourceContents(text: text, isTruncated: cut)
    }

    public func getPrompt(name: String, arguments: [String: String], timeout: Duration) async throws -> MCPPromptMessages {
        var params: [String: JSONValue] = ["name": .string(name)]
        if !arguments.isEmpty { params["arguments"] = .object(arguments.mapValues { .string($0) }) }
        let result = try await call("prompts/get", .object(params), timeout: timeout, what: "the prompt \(name)")
        var messages: [MCPPromptMessage] = []
        var room = Self.maxPromptBytes
        var truncated = false
        for item in result["messages"]?.arrayValue ?? [] {
            guard let content = item["content"] else { continue }
            var uri: String?
            let text: String
            switch content["type"]?.stringValue {
            case "text":
                guard let own = content["text"]?.stringValue else { continue }
                text = own
            case "resource":
                let resource = content["resource"]
                uri = Self.label(resource?["uri"]?.stringValue ?? "resource")
                text = resource?["text"]?.stringValue ?? "[binary resource not shown]"
            case "resource_link":
                text = "[link \(Self.label(content["name"]?.stringValue ?? "")): \(Self.label(content["uri"]?.stringValue ?? ""))]"
            case "image", "audio":
                text = "[\(content["type"]?.stringValue ?? "binary") content not shown]"
            default:
                continue
            }
            guard room > 0, messages.count < 100 else {
                truncated = true
                break
            }
            let (kept, cut) = Self.cut(text, toBytes: room)
            truncated = truncated || cut
            room -= kept.utf8.count
            let role: MCPPromptMessage.Role = item["role"]?.stringValue == "assistant" ? .assistant : .user
            messages.append(MCPPromptMessage(role: role, text: kept, resourceURI: uri))
        }
        return MCPPromptMessages(messages: messages, isTruncated: truncated)
    }

    private struct PageQuery {
        var method: String
        var key: String
        var limit: Int
        var timeout: Duration
        var what: String
    }

    /// One list across its pages, at most `maxPages` of them and `limit` entries.
    private func pages<Entry>(_ query: PageQuery, parse: (JSONValue) -> Entry?) async throws -> [Entry] {
        var entries: [Entry] = []
        var cursor: String?
        for _ in 0..<Self.maxPages {
            let params: JSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let page = try await call(query.method, params, timeout: query.timeout, what: query.what)
            for item in page[query.key]?.arrayValue ?? [] {
                guard let entry = parse(item) else { continue }
                entries.append(entry)
                if entries.count >= query.limit {
                    return entries
                }
            }
            guard let next = page["nextCursor"]?.stringValue, !next.isEmpty else { break }
            cursor = next
        }
        return entries
    }

    /// A name or a type on one line.
    private static func label(_ text: String) -> String {
        String(text.prefix(maxURILength).map { $0.isNewline ? " " : $0 })
    }

    private static func describe(_ text: String?) -> String {
        String((text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000))
    }

    /// Cuts on a character boundary so the result is at most `limit` bytes of UTF-8.
    static func cut(_ text: String, toBytes limit: Int) -> (text: String, isCut: Bool) {
        guard text.utf8.count > limit else {
            return (text, false)
        }
        var index = text.utf8.index(text.utf8.startIndex, offsetBy: max(0, limit))
        while index > text.startIndex, index.samePosition(in: text) == nil {
            index = text.utf8.index(before: index)
        }
        return (String(text[..<index]), true)
    }
}
