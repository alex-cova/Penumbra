import Foundation
import MCP
import UmbraMCPSupport

/// Read-only IDE tools registered on Umbra's embedded MCP server.
enum IDEMCPTools {
    static func effectiveWorkspace(argument: String?, context: Server.HandlerContext) -> String? {
        if let argument, !argument.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return argument
        }
        return context.httpRequest?.value(forHeader: UmbraMCPConstants.workspaceHeader)
    }

    // MARK: - Argument Schemas

    private struct EmptyArgs: Decodable, Sendable {}

    private struct WorkspaceArgs: Decodable, Sendable {
        var workspace: String?
    }

    private struct ReadFileArgs: Decodable, Sendable {
        var workspace: String?
        var path: String
        var offset: Int?
        var limit: Int?
    }

    private struct DiagnosticsArgs: Decodable, Sendable {
        var workspace: String?
        var path: String?
        var fresh: Bool?
    }

    private struct FindSymbolArgs: Decodable, Sendable {
        var workspace: String?
        var query: String
        var limit: Int?
    }

    private struct ExploreSymbolArgs: Decodable, Sendable {
        var workspace: String?
        var name: String
        var path: String?
        var line: Int?
    }

    private struct SymbolPositionArgs: Decodable, Sendable {
        var workspace: String?
        var path: String
        var line: Int
        var symbol: String
        var occurrence: Int?
    }

    private struct GitDiffArgs: Decodable, Sendable {
        var workspace: String?
        var path: String?
        var staged: Bool?
    }

    private struct OpenFileArgs: Decodable, Sendable {
        var workspace: String?
        var path: String
        var line: Int?
        var column: Int?
    }

    static let workspaceProperty: Value = [
        "type": "string",
        "description": "Optional workspace window ID, project root path, or folder name. Defaults to the active Umbra window.",
    ]

    static let symbolPositionSchema: Value = [
        "type": "object",
        "properties": [
            "workspace": workspaceProperty,
            "path": ["type": "string", "description": "Project-relative path of the source file containing the symbol."],
            "line": ["type": "integer", "description": "1-based line number where the symbol appears."],
            "symbol": ["type": "string", "description": "Exact identifier text as written on that line."],
            "occurrence": ["type": "integer", "description": "1-based occurrence index when the symbol appears more than once on that line."],
        ],
        "required": ["path", "line", "symbol"],
    ]

    // MARK: - Registration

    static func registerReadOnlyTools(on server: Server, provider: any IDEMCPWorkspaceProvider) async {
        await server.addTool(
            Tool(
                name: "list_workspaces",
                description: "List open Umbra workspace windows, their project roots, active files, and diagnostic counts.",
                inputSchema: ["type": "object", "properties": [:]],
                title: "List Workspaces",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: EmptyArgs.self,
            output: IDEMCPListWorkspacesOutput.self
        ) { _, _ in
            let workspaces = await provider.listWorkspaces()
            return IDEMCPListWorkspacesOutput(workspaces: workspaces)
        }

        await server.addTool(
            Tool(
                name: "get_editor_state",
                description: "Inspect the active file, current selection, open tabs, unsaved buffers, and problem counts for an Umbra workspace.",
                inputSchema: [
                    "type": "object",
                    "properties": ["workspace": workspaceProperty],
                ],
                title: "Get Editor State",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: WorkspaceArgs.self,
            output: IDEMCPEditorState.self
        ) { args, context in
            try await provider.editorState(workspace: effectiveWorkspace(argument: args.workspace, context: context))
        }

        await server.addTool(
            Tool(
                name: "read_file",
                description: "Read a project file from Umbra's live open buffer (including unsaved edits) or disk, with 1-based line numbering and optional offset/limit.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": workspaceProperty,
                        "path": ["type": "string", "description": "Project-relative file path."],
                        "offset": ["type": "integer", "description": "1-based starting line number (default 1)."],
                        "limit": ["type": "integer", "description": "Maximum number of lines to return (default 400, max 2000)."],
                    ],
                    "required": ["path"],
                ],
                title: "Read File",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: ReadFileArgs.self,
            output: IDEMCPFileReadResult.self
        ) { args, context in
            try await provider.readFile(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                offset: args.offset,
                limit: args.limit
            )
        }

        await server.addTool(
            Tool(
                name: "get_diagnostics",
                description: "Read current compiler, linter, and language-server diagnostics from Umbra's Problems store, optionally filtered to a file path or refreshed via javac.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": workspaceProperty,
                        "path": ["type": "string", "description": "Optional project-relative file or folder path filter."],
                        "fresh": ["type": "boolean", "description": "When true and `path` is a Java file, request fresh compiler diagnostics."],
                    ],
                ],
                title: "Get Diagnostics",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: DiagnosticsArgs.self,
            output: IDEMCPDiagnosticsResult.self
        ) { args, context in
            try await provider.diagnostics(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                fresh: args.fresh ?? false
            )
        }

        await server.addTool(
            Tool(
                name: "find_symbol",
                description: "Search indexed Java, Swift, and TypeScript project declarations by name or camel-hump query.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": workspaceProperty,
                        "query": ["type": "string", "description": "Symbol name or camel-hump query, e.g. 'OrderService' or 'OrdSer'."],
                        "limit": ["type": "integer", "description": "Maximum results to return (default 20, max 50)."],
                    ],
                    "required": ["query"],
                ],
                title: "Find Symbol",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: FindSymbolArgs.self,
            output: IDEMCPFindSymbolResult.self
        ) { args, context in
            try await provider.findSymbol(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                query: args.query,
                limit: args.limit ?? 20
            )
        }

        await server.addTool(
            Tool(
                name: "explore_symbol",
                description: "Inspect a symbol's declaration, members, implementations, and usages in one call by simple or qualified name.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": workspaceProperty,
                        "name": ["type": "string", "description": "Simple or qualified symbol name (e.g. 'Calc', 'Calc.add', 'demo.Calc.add')."],
                        "path": ["type": "string", "description": "Optional project-relative file path to disambiguate matching declarations."],
                        "line": ["type": "integer", "description": "Optional 1-based line number to disambiguate matching declarations."],
                    ],
                    "required": ["name"],
                ],
                title: "Explore Symbol",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: ExploreSymbolArgs.self,
            output: IDEMCPExploreSymbolResult.self
        ) { args, context in
            try await provider.exploreSymbol(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                name: args.name,
                path: args.path,
                line: args.line
            )
        }

        await server.addTool(
            Tool(
                name: "go_to_definition",
                description: "Navigate to the declaration(s) of a symbol at a specific file, 1-based line, and identifier.",
                inputSchema: symbolPositionSchema,
                title: "Go to Definition",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: SymbolPositionArgs.self,
            output: IDEMCPNavigationResult.self
        ) { args, context in
            try await provider.goToDefinition(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                line: args.line,
                symbol: args.symbol,
                occurrence: args.occurrence
            )
        }

        await server.addTool(
            Tool(
                name: "find_usages",
                description: "Find all semantic references to a symbol at a specific file, 1-based line, and identifier.",
                inputSchema: symbolPositionSchema,
                title: "Find Usages",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: SymbolPositionArgs.self,
            output: IDEMCPNavigationResult.self
        ) { args, context in
            try await provider.findUsages(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                line: args.line,
                symbol: args.symbol,
                occurrence: args.occurrence
            )
        }

        await server.addTool(
            Tool(
                name: "hover",
                description: "Get type signature and documentation for a symbol at a specific file, 1-based line, and identifier.",
                inputSchema: symbolPositionSchema,
                title: "Hover Symbol",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: SymbolPositionArgs.self,
            output: IDEMCPHoverResult.self
        ) { args, context in
            try await provider.hover(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                line: args.line,
                symbol: args.symbol,
                occurrence: args.occurrence
            )
        }

        await server.addTool(
            Tool(
                name: "git_status",
                description: "Show the current git branch, modified/staged/untracked files, and unsaved editor buffers.",
                inputSchema: [
                    "type": "object",
                    "properties": ["workspace": workspaceProperty],
                ],
                title: "Git Status",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: WorkspaceArgs.self,
            output: IDEMCPGitStatusResult.self
        ) { args, context in
            try await provider.gitStatus(workspace: effectiveWorkspace(argument: args.workspace, context: context))
        }

        await server.addTool(
            Tool(
                name: "git_diff",
                description: "Show unified git diffs for the working tree or staged changes, excluding protected credential files.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": workspaceProperty,
                        "path": ["type": "string", "description": "Optional project-relative file or folder path filter."],
                        "staged": ["type": "boolean", "description": "When true, show staged changes only (default false)."],
                    ],
                ],
                title: "Git Diff",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: GitDiffArgs.self,
            output: IDEMCPGitDiffResult.self
        ) { args, context in
            try await provider.gitDiff(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                staged: args.staged ?? false
            )
        }

        await server.addTool(
            Tool(
                name: "open_file",
                description: "Open and focus a project file in Umbra's editor at an optional 1-based line and column.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": workspaceProperty,
                        "path": ["type": "string", "description": "Project-relative file path to open."],
                        "line": ["type": "integer", "description": "Optional 1-based line number to jump to."],
                        "column": ["type": "integer", "description": "Optional 1-based column number."],
                    ],
                    "required": ["path"],
                ],
                title: "Open File in Editor",
                annotations: [.readOnly, .idempotent, .closedWorld]
            ),
            arguments: OpenFileArgs.self,
            output: IDEMCPOpenFileResult.self
        ) { args, context in
            try await provider.openFile(
                workspace: effectiveWorkspace(argument: args.workspace, context: context),
                path: args.path,
                line: args.line,
                column: args.column
            )
        }
    }
}
