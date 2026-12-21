import Foundation
import MCP

/// Opt-in build and test runner tools (`run_build`, `run_tests`) backed by the SDK 1.0 `TaskManager`.
/// Registered only when the user enables "Allow builds and tests" in Settings.
enum IDEMCPBuildTools {
    private struct RunBuildArgs: Decodable, Sendable {
        var workspace: String?
        var tasks: [String]?
        var options: [String]?
        var timeoutSeconds: Int?
    }

    private struct RunTestsArgs: Decodable, Sendable {
        var workspace: String?
        var tests: [String]?
        var module: String?
        var options: [String]?
        var timeoutSeconds: Int?
    }

    static func register(
        on server: Server,
        provider: any IDEMCPWorkspaceProvider
    ) async -> [Server.ToolRegistration] {
        let buildRegistration = await server.addTool(
            Tool(
                name: "run_build",
                description: """
                Run a project build (Gradle tasks, Maven goals, or active project system task) inside Umbra \
                respecting the project trust store. Supports MCP task polling and cancellation.
                """,
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": IDEMCPTools.workspaceProperty,
                        "tasks": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Gradle tasks (e.g. ['build']), Maven goals (e.g. ['test-compile']), or project task name. Defaults to the build system's default build task.",
                        ],
                        "options": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional extra CLI arguments for Gradle or Maven.",
                        ],
                        "timeoutSeconds": [
                            "type": "integer",
                            "description": "Optional timeout in seconds (default 300, max 900).",
                        ],
                    ],
                ],
                title: "Run Project Build",
                annotations: [.nonDestructive, .openWorld],
                execution: .taskOptional
            ),
            arguments: RunBuildArgs.self
        ) { args, context in
            let workspaceArg = IDEMCPTools.effectiveWorkspace(argument: args.workspace, context: context)
            return try await context.runAsTask(timeToLive: .seconds(900), pollInterval: .milliseconds(500)) { task in
                try? await task.reportProgress(0.0, total: 1.0, message: "Starting project build…")
                let result = try await provider.runBuild(
                    workspace: workspaceArg,
                    tasks: args.tasks,
                    options: args.options ?? [],
                    timeoutSeconds: args.timeoutSeconds,
                    onProgress: { message in
                        try? await task.reportProgress(0.25, total: 1.0, message: message)
                    }
                )
                try? await task.reportProgress(1.0, total: 1.0, message: result.succeeded ? "Build succeeded" : "Build finished with errors")
                return try CallTool.Result(
                    content: [.text(result.summary)],
                    structuredContent: result,
                    isError: false
                )
            }
        }

        let testsRegistration = await server.addTool(
            Tool(
                name: "run_tests",
                description: """
                Run Gradle or Maven tests inside Umbra respecting the project trust store, returning structured \
                results and failure summaries. Supports MCP task polling and cancellation.
                """,
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "workspace": IDEMCPTools.workspaceProperty,
                        "tests": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional test filters (e.g. ['com.example.FooTest'] or ['FooTest.bar']).",
                        ],
                        "module": [
                            "type": "string",
                            "description": "Optional Gradle project path (e.g. ':app') or Maven module path.",
                        ],
                        "options": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional extra CLI arguments for Gradle or Maven.",
                        ],
                        "timeoutSeconds": [
                            "type": "integer",
                            "description": "Optional timeout in seconds (default 300, max 900).",
                        ],
                    ],
                ],
                title: "Run Project Tests",
                annotations: [.nonDestructive, .openWorld],
                execution: .taskOptional
            ),
            arguments: RunTestsArgs.self
        ) { args, context in
            let workspaceArg = IDEMCPTools.effectiveWorkspace(argument: args.workspace, context: context)
            return try await context.runAsTask(timeToLive: .seconds(900), pollInterval: .milliseconds(500)) { task in
                try? await task.reportProgress(0.0, total: 1.0, message: "Starting project tests…")
                let result = try await provider.runTests(
                    workspace: workspaceArg,
                    tests: args.tests ?? [],
                    module: args.module,
                    options: args.options ?? [],
                    timeoutSeconds: args.timeoutSeconds,
                    onProgress: { message in
                        try? await task.reportProgress(0.25, total: 1.0, message: message)
                    }
                )
                try? await task.reportProgress(1.0, total: 1.0, message: result.succeeded ? "Tests passed" : "Tests finished with failures")
                return try CallTool.Result(
                    content: [.text(result.summary)],
                    structuredContent: result,
                    isError: false
                )
            }
        }

        return [buildRegistration, testsRegistration]
    }
}
