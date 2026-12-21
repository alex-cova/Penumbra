import Foundation
import MCP

/// Prompts and argument completions registered on Umbra's embedded MCP server.
enum IDEMCPPrompts {
    static let fixDiagnosticsName = "fix_diagnostics"
    static let explainSelectionName = "explain_selection"

    static func register(on server: Server, provider: any IDEMCPWorkspaceProvider) async {
        await server.addPrompt(
            Prompt(
                name: fixDiagnosticsName,
                title: "Fix Current Diagnostics",
                description: "Gather current errors and warnings from Umbra's Problems store and draft a targeted fix plan.",
                arguments: [
                    Prompt.Argument(
                        name: "workspace",
                        title: "Workspace",
                        description: "Optional workspace ID or project root path (defaults to active window).",
                        isRequired: false
                    ),
                    Prompt.Argument(
                        name: "path",
                        title: "File Path",
                        description: "Optional project-relative file path to scope diagnostics.",
                        isRequired: false
                    ),
                ]
            )
        ) { arguments, context in
            let workspaceArg = IDEMCPTools.effectiveWorkspace(argument: arguments["workspace"], context: context)
            let pathArg = arguments["path"]
            let result = try await provider.diagnostics(workspace: workspaceArg, path: pathArg, fresh: false)

            var lines: [String] = [
                "Inspect and fix the following diagnostics from Umbra workspace \(result.workspaceID):",
            ]
            if result.problems.isEmpty {
                lines.append("There are currently no reported diagnostics" + (pathArg.map { " for \($0)" } ?? "") + ".")
            } else {
                for item in result.problems.prefix(50) {
                    lines.append("- [\(item.severity)] \(item.path):\(item.line) (\(item.source)): \(item.message)")
                }
                if result.truncatedCount > 0 {
                    lines.append("… and \(result.truncatedCount) more diagnostics.")
                }
            }
            lines.append("")
            lines.append("Use `read_file`, `go_to_definition`, and `find_usages` to confirm root causes before proposing or applying changes.")

            return GetPrompt.Result(
                messages: [.user(.text(lines.joined(separator: "\n")))],
                description: "Fix current Umbra workspace diagnostics"
            )
        }

        await server.addPrompt(
            Prompt(
                name: explainSelectionName,
                title: "Explain Active Editor Selection",
                description: "Explain the code currently selected in Umbra's active editor along with surrounding context.",
                arguments: [
                    Prompt.Argument(
                        name: "workspace",
                        title: "Workspace",
                        description: "Optional workspace ID or project root path (defaults to active window).",
                        isRequired: false
                    ),
                ]
            )
        ) { arguments, context in
            let workspaceArg = IDEMCPTools.effectiveWorkspace(argument: arguments["workspace"], context: context)
            let state = try await provider.editorState(workspace: workspaceArg)

            let body: String
            if let selection = state.selection {
                body = """
                Explain the following selection from `\(selection.path)` (lines \(selection.startLine)–\(selection.endLine)):

                ```
                \(selection.text)
                ```

                Summarize what this code does, any edge cases or invariants it depends on, and how it interacts with surrounding symbols.
                """
            } else if let active = state.activeFile {
                body = "No text is currently selected in Umbra. The active file is `\(active)`. Read relevant parts of it with `read_file` and summarize its purpose."
            } else {
                body = "No file or selection is currently active in Umbra workspace \(state.workspaceID)."
            }

            return GetPrompt.Result(
                messages: [.user(.text(body))],
                description: "Explain the active selection in Umbra"
            )
        }

        // MARK: - Argument Completions

        let workspaceCompletionHandler: @Sendable (Complete.Parameters, Server.HandlerContext) async throws -> Complete.Result = { params, _ in
            let prefix = params.argument.value.lowercased()
            let workspaces = await provider.listWorkspaces()
            let candidates = workspaces.map(\.id).filter { prefix.isEmpty || $0.lowercased().hasPrefix(prefix) }
            return Complete.Result(
                completion: .init(
                    values: Array(candidates.prefix(100)),
                    total: candidates.count,
                    hasMore: candidates.count > 100
                )
            )
        }

        let pathCompletionHandler: @Sendable (Complete.Parameters, Server.HandlerContext) async throws -> Complete.Result = { params, _ in
            let workspaceID = params.context?.arguments["workspace"] ?? params.context?.arguments["workspaceId"]
            let suggestions = await provider.fileSuggestions(
                workspace: workspaceID,
                query: params.argument.value,
                limit: 50
            )
            return Complete.Result(
                completion: .init(
                    values: suggestions,
                    total: suggestions.count,
                    hasMore: false
                )
            )
        }

        await server.addCompletion(for: .prompt(named: fixDiagnosticsName), argument: "workspace", handler: workspaceCompletionHandler)
        await server.addCompletion(for: .prompt(named: fixDiagnosticsName), argument: "path", handler: pathCompletionHandler)
        await server.addCompletion(for: .prompt(named: explainSelectionName), argument: "workspace", handler: workspaceCompletionHandler)

        await server.addCompletion(for: .resource(uri: IDEMCPResources.diagnosticsTemplateURI), argument: "workspaceId", handler: workspaceCompletionHandler)
        await server.addCompletion(for: .resource(uri: IDEMCPResources.selectionTemplateURI), argument: "workspaceId", handler: workspaceCompletionHandler)
        await server.addCompletion(for: .resource(uri: IDEMCPResources.fileTemplateURI), argument: "workspaceId", handler: workspaceCompletionHandler)
        await server.addCompletion(for: .resource(uri: IDEMCPResources.fileTemplateURI), argument: "path", handler: pathCompletionHandler)
    }
}
