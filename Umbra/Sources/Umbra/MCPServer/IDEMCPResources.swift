import Foundation
import MCP

/// Static resources and RFC 6570 resource templates exposed by Umbra's MCP server.
enum IDEMCPResources {
    static let workspacesURI = "umbra://workspaces"
    static let diagnosticsTemplateURI = "umbra://workspace/{workspaceId}/diagnostics"
    static let selectionTemplateURI = "umbra://workspace/{workspaceId}/selection"
    static let fileTemplateURI = "umbra://workspace/{workspaceId}/file/{+path}"

    static func register(on server: Server, provider: any IDEMCPWorkspaceProvider) async throws {
        await server.addResource(
            Resource(
                name: "workspaces",
                uri: workspacesURI,
                title: "Open Umbra Workspaces",
                description: "JSON list of open Umbra workspace windows, project roots, active files, and diagnostic counts.",
                mimeType: "application/json"
            )
        ) { _ in
            let workspaces = await provider.listWorkspaces()
            let text = try Self.encodeJSON(IDEMCPListWorkspacesOutput(workspaces: workspaces))
            return ReadResource.Result(contents: [
                .text(text, uri: workspacesURI, mimeType: "application/json"),
            ])
        }

        try await server.addResourceTemplate(
            Resource.Template(
                uriTemplate: diagnosticsTemplateURI,
                name: "workspace_diagnostics",
                title: "Workspace Diagnostics",
                description: "Current diagnostics from Umbra's Problems store for the specified workspace.",
                mimeType: "application/json"
            )
        ) { uri, variables, _ in
            let workspaceID = try Self.requireVariable("workspaceId", in: variables, uri: uri)
            let result = try await Self.mappingErrors(uri: uri) {
                try await provider.diagnostics(workspace: workspaceID, path: nil, fresh: false)
            }
            let text = try Self.encodeJSON(result)
            return ReadResource.Result(contents: [
                .text(text, uri: uri, mimeType: "application/json"),
            ])
        }

        try await server.addResourceTemplate(
            Resource.Template(
                uriTemplate: selectionTemplateURI,
                name: "workspace_selection",
                title: "Active Editor Selection",
                description: "Current editor state and active selection for the specified workspace.",
                mimeType: "application/json"
            )
        ) { uri, variables, _ in
            let workspaceID = try Self.requireVariable("workspaceId", in: variables, uri: uri)
            let state = try await Self.mappingErrors(uri: uri) {
                try await provider.editorState(workspace: workspaceID)
            }
            let text = try Self.encodeJSON(state)
            return ReadResource.Result(contents: [
                .text(text, uri: uri, mimeType: "application/json"),
            ])
        }

        try await server.addResourceTemplate(
            Resource.Template(
                uriTemplate: fileTemplateURI,
                name: "workspace_file",
                title: "Workspace File",
                description: "Live contents (including unsaved editor edits) of a project file inside the workspace, checked against PathJail and SecretFilePolicy.",
                mimeType: "text/plain"
            )
        ) { uri, variables, _ in
            let workspaceID = try Self.requireVariable("workspaceId", in: variables, uri: uri)
            let rawPath = try Self.requireVariable("path", in: variables, uri: uri)

            // Reject NUL bytes, leading slashes (absolute escape), or `..` segments that arrived via
            // percent-encoding (%2E%2E, %2F, %00) before delegating to the workspace PathJail.
            if rawPath.hasPrefix("/") {
                throw MCPError.invalidParams("Resource file path must be project-relative.")
            }
            do {
                try IDEMCPPathValidator.rejectSuspiciousPath(rawPath)
            } catch {
                throw MCPError.invalidParams(error.localizedDescription)
            }

            let file = try await Self.mappingErrors(uri: uri) {
                try await provider.readFile(workspace: workspaceID, path: rawPath, offset: 1, limit: 2_000)
            }
            return ReadResource.Result(contents: [
                .text(file.content, uri: uri, mimeType: "text/plain"),
            ])
        }
    }

    private static func requireVariable(
        _ name: String,
        in variables: [String: String],
        uri: String
    ) throws -> String {
        guard let value = variables[name], !value.isEmpty else {
            throw MCPError.invalidParams("Missing template variable '\(name)' in URI '\(uri)'.")
        }
        guard !value.contains("\0") else {
            throw MCPError.invalidParams("Template variable '\(name)' contains a NUL byte.")
        }
        return value
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private static func mappingErrors<T>(uri: String, _ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as IDEMCPWorkspaceError {
            switch error {
            case .noWorkspaceOpen, .workspaceNotFound, .fileNotFound:
                throw MCPError.resourceNotFound(uri: uri, message: error.localizedDescription)
            case .invalidPath, .secretFileRefused, .writeProtected, .noProjectRoot:
                throw MCPError.invalidParams(error.localizedDescription)
            default:
                throw MCPError.internalError(error.localizedDescription)
            }
        }
    }
}
