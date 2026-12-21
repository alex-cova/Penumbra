import Foundation
import MCP

/// Opt-in mutating tools (`edit_file`, `rename_symbol`). Registered only when the user enables
/// "Allow file edits and refactoring" in Settings; toggling emits `notifications/tools/list_changed`.
enum IDEMCPWriteTools {
    private struct EditFileArgs: Decodable, Sendable {
        var workspace: String?
        var path: String
        var replacements: [IDEMCPEditReplacement]
    }

    private struct RenameSymbolArgs: Decodable, Sendable {
        var workspace: String?
        var path: String
        var line: Int
        var symbol: String
        var occurrence: Int?
        var newName: String
    }

    static func register(
        on server: Server,
        provider: any IDEMCPWorkspaceProvider
    ) async -> [Server.ToolRegistration] {
        let editRegistration = await server.addTool(
            Tool(
                name: "edit_file",
                description: """
                Apply targeted exact-text replacements to a project file through Umbra's edit pipeline \
                (single undo step for open buffers, atomic write for closed files, Local History recorded, \
                PathJail + SecretFilePolicy + WriteProtection enforced).
                """,
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": IDEMCPTools.workspaceProperty,
                        "path": ["type": "string", "description": "Project-relative file path to edit."],
                        "replacements": [
                            "type": "array",
                            "description": "Ordered list of exact text replacements to apply.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "oldText": ["type": "string", "description": "Exact existing text to replace."],
                                    "newText": ["type": "string", "description": "Replacement text."],
                                    "replaceAll": ["type": "boolean", "description": "Replace all occurrences instead of requiring a unique match (default false)."],
                                ],
                                "required": ["oldText", "newText"],
                            ],
                        ],
                    ],
                    "required": ["path", "replacements"],
                ],
                title: "Edit File",
                annotations: [.nonDestructive, .closedWorld]
            ),
            arguments: EditFileArgs.self,
            output: IDEMCPEditFileResult.self
        ) { args, context in
            try await provider.editFile(
                workspace: IDEMCPTools.effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                replacements: args.replacements
            )
        }

        let renameRegistration = await server.addTool(
            Tool(
                name: "rename_symbol",
                description: """
                Semantically rename a symbol across the project using Umbra's language rename engine, \
                applied as a single undoable refactoring transaction (Edit ▸ Undo Rename).
                """,
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": IDEMCPTools.workspaceProperty,
                        "path": ["type": "string", "description": "Project-relative path of the source file containing the symbol."],
                        "line": ["type": "integer", "description": "1-based line number where the symbol appears."],
                        "symbol": ["type": "string", "description": "Exact identifier text as written on that line."],
                        "occurrence": ["type": "integer", "description": "1-based occurrence index when the symbol appears more than once on that line."],
                        "newName": ["type": "string", "description": "New identifier name for the symbol."],
                    ],
                    "required": ["path", "line", "symbol", "newName"],
                ],
                title: "Rename Symbol",
                annotations: [.nonDestructive, .closedWorld]
            ),
            arguments: RenameSymbolArgs.self,
            output: IDEMCPRenameResult.self
        ) { args, context in
            try await provider.renameSymbol(
                workspace: IDEMCPTools.effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                line: args.line,
                symbol: args.symbol,
                occurrence: args.occurrence,
                newName: args.newName
            )
        }

        return [editRegistration, renameRegistration]
    }
}
