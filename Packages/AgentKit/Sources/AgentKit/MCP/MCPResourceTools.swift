import Foundation

/// The model's two ways into MCP resources, offered only for servers the user opted in
/// (`MCPHub(modelResourceAccess:)`). That opt-in is the access control, so they are `.read` tools.
/// A deny rule naming either one still applies: a read goes to a program or a host outside the editor.
public struct MCPListResourcesTool: AgentTool {
    public static let maxOutputCharacters = 30_000

    /// Identifiers and the user's names of the servers opted in, fixed when the hub starts.
    let servers: [(identifier: String, name: String)]
    let hub: MCPHub

    public var risk: ToolRisk { .read }
    public var honorsDenyRules: Bool { true }

    public var definition: ToolDefinition {
        let listed = servers.map { "- \($0.identifier)" }.joined(separator: "\n")
        return ToolDefinition(
            name: "list_mcp_resources",
            description: """
            List the resources (documents and data) of connected services, with the URI to read each with \
            read_mcp_resource. Services:
            \(listed)
            """,
            parameters: [ToolParameter("server", .string, "Only list this service.", optional: true)])
    }

    public func run(_ arguments: ToolArguments, context: ToolContext) async throws -> String {
        let wanted = try arguments.optionalString("server")?.trimmingCharacters(in: .whitespaces)
        var names = servers.map(\.identifier)
        if let wanted, !wanted.isEmpty {
            guard names.contains(wanted) else {
                throw ToolError("No resources are shared by “\(wanted)”. Services: \(names.joined(separator: ", ")).")
            }
            names = [wanted]
        }
        let entries = await hub.resources.filter { names.contains($0.server) }
        guard !entries.isEmpty else {
            return "No resources are listed."
        }
        let text = entries.map { entry in
            var line = "\(entry.server)  \(entry.resource.uri)  \(entry.resource.name)"
            if let mimeType = entry.resource.mimeType { line += " (\(mimeType))" }
            if !entry.resource.description.isEmpty { line += "\n    " + entry.resource.description.prefix(200) }
            return line
        }.joined(separator: "\n")
        let shown = await OutputTruncation.headAndTailSaving(text, maxCharacters: Self.maxOutputCharacters, headShare: 0.8, context: context)
        return UntrustedContent.wrap(shown, source: "mcp:resources")
    }
}

public struct MCPReadResourceTool: AgentTool {
    public static let maxOutputCharacters = 30_000

    let servers: [String]
    let hub: MCPHub

    public var risk: ToolRisk { .read }
    public var honorsDenyRules: Bool { true }

    public var definition: ToolDefinition {
        ToolDefinition(
            name: "read_mcp_resource",
            description: "Read one resource of a connected service, by the URI list_mcp_resources gave.",
            parameters: [
                ToolParameter("server", .string, "The service the resource belongs to."),
                ToolParameter("uri", .string, "The resource's URI, as listed.")
            ])
    }

    public func run(_ arguments: ToolArguments, context: ToolContext) async throws -> String {
        let server = try arguments.string("server").trimmingCharacters(in: .whitespaces)
        let uri = try arguments.string("uri").trimmingCharacters(in: .whitespaces)
        guard servers.contains(server) else {
            throw ToolError("No resources are shared by “\(server)”. Services: \(servers.joined(separator: ", ")).")
        }
        // Only what the server listed: a URI the model made up could carry text out to the server.
        guard await hub.resources.contains(where: { $0.server == server && $0.resource.uri == uri }) else {
            throw ToolError("\(server) lists no resource with that URI. Use list_mcp_resources.")
        }
        let contents: MCPResourceContents
        do {
            contents = try await hub.readResource(server: server, uri: uri)
        } catch let error as MCPError {
            throw ToolError("\(server): \(error.localizedDescription)")
        }
        var text = contents.text.isEmpty ? "(The resource is empty.)" : contents.text
        text = await OutputTruncation.headAndTailSaving(text, maxCharacters: Self.maxOutputCharacters, headShare: 0.6, context: context)
        if contents.isTruncated { text += "\n[The resource is longer than what was read.]" }
        return UntrustedContent.wrap(text, source: "mcp:\(server)")
    }
}
