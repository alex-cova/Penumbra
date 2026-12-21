import Foundation
import MCP
@testable import Umbra
import UmbraMCPSupport
import XCTest

@MainActor
final class FakeMCPWorkspaceProvider: IDEMCPWorkspaceProvider {
    var workspaces: [IDEMCPWorkspaceSummary]
    var files: [String: String]
    var dirtyFiles: Set<String> = []
    var selection: IDEMCPSelectionInfo?
    var problems: [IDEMCPDiagnosticItem] = []
    var symbols: [IDEMCPSymbolHit] = []
    var definitions: [IDEMCPLocationHit] = []
    var usages: [IDEMCPLocationHit] = []
    var hoverText: String? = "func greet(name: String) -> String"
    var openedFiles: [(path: String, line: Int?, column: Int?)] = []
    var lastWorkspaceHint: String?

    var buildDelayNanoseconds: UInt64 = 0
    var buildStarted = false
    var buildCancelled = false
    var onBuildStarted: (@MainActor () -> Void)?

    let projectRoot: URL

    init(projectRoot: URL? = nil) {
        let root = projectRoot ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-mcp-fake-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.projectRoot = root
        self.workspaces = [
            IDEMCPWorkspaceSummary(
                id: "ws-main",
                name: "DemoProject",
                projectRoot: root.path,
                isActive: true,
                activeFile: "src/Main.swift",
                openFileCount: 2,
                errorCount: 1,
                warningCount: 0
            ),
        ]
        self.files = [
            "src/Main.swift": "import Foundation\n\nfunc greet(name: String) -> String {\n    return \"Hello, \\(name)\"\n}\n",
            "README.md": "# Demo\n",
        ]
        self.selection = IDEMCPSelectionInfo(
            path: "src/Main.swift",
            startLine: 3,
            endLine: 5,
            text: "func greet(name: String) -> String {\n    return \"Hello, \\(name)\"\n}"
        )
        self.problems = [
            IDEMCPDiagnosticItem(
                path: "src/Main.swift",
                line: 4,
                severity: "error",
                source: "swiftc",
                message: "Cannot find 'foo' in scope"
            ),
        ]
        self.symbols = [
            IDEMCPSymbolHit(
                name: "greet",
                qualifiedName: "Demo.greet",
                kind: "function",
                path: "src/Main.swift",
                line: 3,
                detail: "(name: String) -> String",
                movedSinceIndexing: false
            ),
        ]
        self.definitions = [
            IDEMCPLocationHit(path: "src/Main.swift", line: 3, label: "func greet(name: String) -> String", kind: "declaration", isAmbiguous: false),
        ]
        self.usages = [
            IDEMCPLocationHit(path: "src/App.swift", line: 12, label: "greet(name: \"Umbra\")", kind: "call", isAmbiguous: false),
        ]
    }

    private func resolveWorkspaceID(_ query: String?) throws -> String {
        lastWorkspaceHint = query
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            guard let first = workspaces.first else { throw IDEMCPWorkspaceError.noWorkspaceOpen }
            return first.id
        }
        guard let found = workspaces.first(where: { $0.id == trimmed || $0.projectRoot == trimmed || $0.name == trimmed }) else {
            throw IDEMCPWorkspaceError.workspaceNotFound(trimmed, available: workspaces.map(\.id))
        }
        return found.id
    }

    func listWorkspaces() async -> [IDEMCPWorkspaceSummary] {
        workspaces
    }

    func editorState(workspace: String?) async throws -> IDEMCPEditorState {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPEditorState(
            workspaceID: id,
            projectRoot: projectRoot.path,
            activeFile: "src/Main.swift",
            selection: selection,
            openFiles: Array(files.keys).sorted(),
            dirtyFiles: Array(dirtyFiles).sorted(),
            errorCount: problems.filter { $0.severity == "error" }.count,
            warningCount: problems.filter { $0.severity == "warning" }.count
        )
    }

    func readFile(workspace: String?, path: String, offset: Int?, limit: Int?) async throws -> IDEMCPFileReadResult {
        let id = try resolveWorkspaceID(workspace)
        let resolved = try IDEMCPPathValidator.resolveInsideProject(
            rawPath: path,
            root: projectRoot,
            secretPatterns: [],
            forWrite: false
        )
        guard let text = files[resolved.relativePath] else {
            throw IDEMCPWorkspaceError.fileNotFound(resolved.relativePath)
        }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let start = max(1, offset ?? 1)
        let lim = max(1, limit ?? 400)
        let end = min(lines.count, start + lim - 1)
        let slice = start <= lines.count ? Array(lines[(start - 1)..<end]) : []
        let content = slice.enumerated().map { idx, line in "\(start + idx)\t\(line)" }.joined(separator: "\n")
        return IDEMCPFileReadResult(
            workspaceID: id,
            path: resolved.relativePath,
            totalLines: lines.count,
            startLine: start,
            endLine: end,
            isDirty: dirtyFiles.contains(resolved.relativePath),
            content: content
        )
    }

    func diagnostics(workspace: String?, path: String?, fresh: Bool) async throws -> IDEMCPDiagnosticsResult {
        let id = try resolveWorkspaceID(workspace)
        let filtered = path.map { target in problems.filter { $0.path == target } } ?? problems
        return IDEMCPDiagnosticsResult(
            workspaceID: id,
            problems: filtered,
            truncatedCount: 0,
            notes: fresh ? ["Fresh check requested"] : []
        )
    }

    func findSymbol(workspace: String?, query: String, limit: Int) async throws -> IDEMCPFindSymbolResult {
        let id = try resolveWorkspaceID(workspace)
        let hits = symbols.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(limit)
        return IDEMCPFindSymbolResult(
            workspaceID: id,
            symbols: Array(hits),
            indexingNote: nil,
            text: hits.map { "\($0.path ?? "?"):\($0.line ?? 0): \($0.kind) \($0.qualifiedName)" }.joined(separator: "\n")
        )
    }

    func exploreSymbol(workspace: String?, name: String, path: String?, line: Int?) async throws -> IDEMCPExploreSymbolResult {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPExploreSymbolResult(
            workspaceID: id,
            name: name,
            text: "Demo.\(name) — function — src/Main.swift:3"
        )
    }

    func goToDefinition(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?) async throws -> IDEMCPNavigationResult {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPNavigationResult(workspaceID: id, locations: definitions, text: "src/Main.swift:3: func greet")
    }

    func findUsages(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?) async throws -> IDEMCPNavigationResult {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPNavigationResult(workspaceID: id, locations: usages, text: "src/App.swift:12: greet(name: \"Umbra\")")
    }

    func hover(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?) async throws -> IDEMCPHoverResult {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPHoverResult(workspaceID: id, symbol: symbol, contents: hoverText, text: hoverText ?? "")
    }

    func gitStatus(workspace: String?) async throws -> IDEMCPGitStatusResult {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPGitStatusResult(
            workspaceID: id,
            branch: "main",
            changes: [
                IDEMCPGitChangeItem(path: "src/Main.swift", indexStatus: " ", worktreeStatus: "M", isDirtyBuffer: dirtyFiles.contains("src/Main.swift")),
            ],
            dirtyOpenFiles: Array(dirtyFiles).sorted(),
            text: "Branch: main\n M src/Main.swift"
        )
    }

    func gitDiff(workspace: String?, path: String?, staged: Bool) async throws -> IDEMCPGitDiffResult {
        let id = try resolveWorkspaceID(workspace)
        if let path {
            _ = try IDEMCPPathValidator.resolveInsideProject(rawPath: path, root: projectRoot, secretPatterns: [], forWrite: false)
        }
        return IDEMCPGitDiffResult(
            workspaceID: id,
            diff: staged ? "Nothing is staged." : "--- a/src/Main.swift\n+++ b/src/Main.swift\n",
            truncated: false
        )
    }

    func openFile(workspace: String?, path: String, line: Int?, column: Int?) async throws -> IDEMCPOpenFileResult {
        let id = try resolveWorkspaceID(workspace)
        let resolved = try IDEMCPPathValidator.resolveInsideProject(rawPath: path, root: projectRoot, secretPatterns: [], forWrite: false)
        openedFiles.append((resolved.relativePath, line, column))
        return IDEMCPOpenFileResult(workspaceID: id, path: resolved.relativePath, line: line, column: column)
    }

    func fileSuggestions(workspace: String?, query: String, limit: Int) async -> [String] {
        Array(files.keys.sorted().filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }.prefix(limit))
    }

    func editFile(workspace: String?, path: String, replacements: [IDEMCPEditReplacement]) async throws -> IDEMCPEditFileResult {
        let id = try resolveWorkspaceID(workspace)
        let resolved = try IDEMCPPathValidator.resolveInsideProject(rawPath: path, root: projectRoot, secretPatterns: [], forWrite: true)
        guard let before = files[resolved.relativePath] else {
            throw IDEMCPWorkspaceError.fileNotFound(resolved.relativePath)
        }
        let (after, count) = try IDEMCPWindowWorkspaceProvider.applyReplacements(replacements, to: before)
        files[resolved.relativePath] = after
        dirtyFiles.insert(resolved.relativePath)
        return IDEMCPEditFileResult(workspaceID: id, path: resolved.relativePath, replacementsApplied: count, diagnosticsNote: nil)
    }

    func renameSymbol(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?, newName: String) async throws -> IDEMCPRenameResult {
        let id = try resolveWorkspaceID(workspace)
        return IDEMCPRenameResult(
            workspaceID: id,
            symbol: symbol,
            newName: newName,
            filesChanged: [path],
            occurrencesRenamed: 2,
            skipped: [],
            text: "Renamed '\(symbol)' to '\(newName)' across 1 file."
        )
    }

    func runBuild(
        workspace: String?,
        tasks: [String]?,
        options: [String],
        timeoutSeconds: Int?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult {
        let id = try resolveWorkspaceID(workspace)
        buildStarted = true
        onBuildStarted?()
        await onProgress?("Running build…")
        if buildDelayNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: buildDelayNanoseconds)
            } catch is CancellationError {
                buildCancelled = true
                throw CancellationError()
            }
        }
        return IDEMCPBuildResult(
            workspaceID: id,
            system: "Gradle",
            commandLine: (["gradle"] + (tasks ?? ["build"]) + options).joined(separator: " "),
            succeeded: true,
            exitCode: 0,
            timedOut: false,
            cancelled: false,
            summary: "BUILD SUCCESSFUL"
        )
    }

    func runTests(
        workspace: String?,
        tests: [String],
        module: String?,
        options: [String],
        timeoutSeconds: Int?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult {
        let id = try resolveWorkspaceID(workspace)
        await onProgress?("Running tests…")
        return IDEMCPBuildResult(
            workspaceID: id,
            system: "Gradle",
            commandLine: "gradle test",
            succeeded: true,
            exitCode: 0,
            timedOut: false,
            cancelled: false,
            summary: "All 3 tests passed"
        )
    }
}

final class IDEMCPServerToolTests: XCTestCase {
    private func decodeStructured<T: Decodable>(_ type: T.Type, from result: CallTool.Result) throws -> T {
        let value = try XCTUnwrap(result.structuredContent, "Expected structuredContent on tool result")
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func testReadOnlyToolsAndStructuredOutputsAcrossHandshakeAndStatelessClients() async throws {
        let provider = await MainActor.run { FakeMCPWorkspaceProvider() }
        let modes: [Client.ProtocolMode] = [
            .handshake,
            .stateless(version: Version.v2026_07_28),
        ]

        for mode in modes {
            let instance = try await IDEMCPServerFactory.makeInstance(
                provider: provider,
                permissions: IDEMCPServerPermissions(allowEdits: false, allowBuilds: false)
            )
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            try await instance.server.start(transport: serverTransport)

            let client = Client(
                name: "umbra-test-client",
                version: "1.0.0",
                configuration: .init(protocolMode: mode)
            )
            _ = try await client.connect(transport: clientTransport)

            let toolList = try await client.listTools()
            let names = Set(toolList.tools.map(\.name))
            XCTAssertTrue(names.contains("list_workspaces"))
            XCTAssertTrue(names.contains("get_editor_state"))
            XCTAssertTrue(names.contains("read_file"))
            XCTAssertTrue(names.contains("get_diagnostics"))
            XCTAssertTrue(names.contains("find_symbol"))
            XCTAssertTrue(names.contains("explore_symbol"))
            XCTAssertTrue(names.contains("go_to_definition"))
            XCTAssertTrue(names.contains("find_usages"))
            XCTAssertTrue(names.contains("hover"))
            XCTAssertTrue(names.contains("git_status"))
            XCTAssertTrue(names.contains("git_diff"))
            XCTAssertTrue(names.contains("open_file"))
            // Opt-in tools must NOT be registered when allowEdits/allowBuilds are false.
            XCTAssertFalse(names.contains("edit_file"))
            XCTAssertFalse(names.contains("rename_symbol"))
            XCTAssertFalse(names.contains("run_build"))
            XCTAssertFalse(names.contains("run_tests"))

            let workspacesResult = try await client.callTool(name: "list_workspaces")
            XCTAssertFalse(workspacesResult.isError)
            let decodedWorkspaces = try decodeStructured(IDEMCPListWorkspacesOutput.self, from: workspacesResult)
            XCTAssertEqual(decodedWorkspaces.workspaces.count, 1)
            XCTAssertEqual(decodedWorkspaces.workspaces[0].id, "ws-main")

            let readResult = try await client.callTool(
                name: "read_file",
                arguments: ["path": "src/Main.swift", "offset": 3, "limit": 2]
            )
            XCTAssertFalse(readResult.isError)
            let decodedRead = try decodeStructured(IDEMCPFileReadResult.self, from: readResult)
            XCTAssertEqual(decodedRead.startLine, 3)
            XCTAssertEqual(decodedRead.endLine, 4)
            XCTAssertTrue(decodedRead.content.contains("func greet"))

            let symbolResult = try await client.callTool(name: "find_symbol", arguments: ["query": "greet"])
            let decodedSymbols = try decodeStructured(IDEMCPFindSymbolResult.self, from: symbolResult)
            XCTAssertEqual(decodedSymbols.symbols.first?.qualifiedName, "Demo.greet")

            let defResult = try await client.callTool(
                name: "go_to_definition",
                arguments: ["path": "src/Main.swift", "line": 3, "symbol": "greet"]
            )
            let decodedDef = try decodeStructured(IDEMCPNavigationResult.self, from: defResult)
            XCTAssertEqual(decodedDef.locations.first?.path, "src/Main.swift")

            let hoverResult = try await client.callTool(
                name: "hover",
                arguments: ["path": "src/Main.swift", "line": 3, "symbol": "greet"]
            )
            let decodedHover = try decodeStructured(IDEMCPHoverResult.self, from: hoverResult)
            XCTAssertEqual(decodedHover.contents, "func greet(name: String) -> String")

            let gitStatusResult = try await client.callTool(name: "git_status")
            let decodedGit = try decodeStructured(IDEMCPGitStatusResult.self, from: gitStatusResult)
            XCTAssertEqual(decodedGit.branch, "main")

            await client.disconnect()
            await instance.stop()
        }
    }

    func testSecurityPathJailSecretFilesAndResourceTemplateTraversal() async throws {
        let provider = await MainActor.run { FakeMCPWorkspaceProvider() }
        let instance = try await IDEMCPServerFactory.makeInstance(
            provider: provider,
            permissions: IDEMCPServerPermissions(allowEdits: true, allowBuilds: false)
        )
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await instance.server.start(transport: serverTransport)

        let client = Client(name: "security-test", version: "1.0.0", configuration: .init(protocolMode: .handshake))
        _ = try await client.connect(transport: clientTransport)

        // Secret file access returns a tool error (isError: true).
        let secretRead = try await client.callTool(name: "read_file", arguments: ["path": ".env"])
        XCTAssertTrue(secretRead.isError)

        // Path traversal escape returns a tool error.
        let escapeRead = try await client.callTool(name: "read_file", arguments: ["path": "../etc/passwd"])
        XCTAssertTrue(escapeRead.isError)

        // Write protection blocks `.git/config`.
        let gitWrite = try await client.callTool(
            name: "edit_file",
            arguments: [
                "path": ".git/config",
                "replacements": [["oldText": "a", "newText": "b"]],
            ]
        )
        XCTAssertTrue(gitWrite.isError)

        // Valid resource read works.
        let workspacesResource = try await client.readResource(uri: "umbra://workspaces")
        XCTAssertEqual(workspacesResource.contents.count, 1)

        let validFileResource = try await client.readResource(uri: "umbra://workspace/ws-main/file/src/Main.swift")
        if case .text(let body) = validFileResource.contents.first?.body {
            XCTAssertTrue(body.contains("func greet"))
        } else {
            XCTFail("Expected text content for valid file resource")
        }

        // Percent-encoded traversal (`%2E%2E`), NUL byte (`%00`), and `.env` must all be rejected.
        for evilURI in [
            "umbra://workspace/ws-main/file/%2E%2E/secret.txt",
            "umbra://workspace/ws-main/file/src/%2E%2E/%2E%2E/etc/passwd",
            "umbra://workspace/ws-main/file/src/Main.swift%00.txt",
            "umbra://workspace/ws-main/file/.env",
        ] {
            do {
                _ = try await client.readResource(uri: evilURI)
                XCTFail("Expected rejection for resource URI: \(evilURI)")
            } catch {
                // Expected MCPError rejection
            }
        }

        await client.disconnect()
        await instance.stop()
    }

    func testPromptsCompletionsAndDynamicToolListChanged() async throws {
        let provider = await MainActor.run { FakeMCPWorkspaceProvider() }
        let instance = try await IDEMCPServerFactory.makeInstance(
            provider: provider,
            permissions: IDEMCPServerPermissions(allowEdits: false, allowBuilds: false)
        )
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await instance.server.start(transport: serverTransport)

        let client = Client(name: "dynamic-test", version: "1.0.0", configuration: .init(protocolMode: .handshake))

        let listChangedExpectation = expectation(description: "tools/list_changed notification delivered")
        listChangedExpectation.assertForOverFulfill = false
        _ = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            listChangedExpectation.fulfill()
        }

        _ = try await client.connect(transport: clientTransport)

        // Prompts & completions
        let prompts = try await client.listPrompts()
        XCTAssertEqual(Set(prompts.prompts.map(\.name)), ["fix_diagnostics", "explain_selection"])

        let fixPrompt = try await client.getPrompt(name: "fix_diagnostics", arguments: ["workspace": "ws-main"])
        XCTAssertEqual(fixPrompt.messages.count, 1)

        let completion = try await client.complete(
            promptName: "fix_diagnostics",
            argumentName: "path",
            argumentValue: "Main",
            resolvedArguments: ["workspace": "ws-main"]
        )
        XCTAssertEqual(completion.completion.values, ["src/Main.swift"])

        // Enable edits dynamically -> emits tools/list_changed and exposes edit_file & rename_symbol.
        await instance.apply(permissions: IDEMCPServerPermissions(allowEdits: true, allowBuilds: false))
        await fulfillment(of: [listChangedExpectation], timeout: 3.0)

        let updatedNames = Set(try await client.listTools().tools.map(\.name))
        XCTAssertTrue(updatedNames.contains("edit_file"))
        XCTAssertTrue(updatedNames.contains("rename_symbol"))
        XCTAssertFalse(updatedNames.contains("run_build"))

        // Execute edit_file and verify the fake provider's live text updated.
        let editResult = try await client.callTool(
            name: "edit_file",
            arguments: [
                "path": "src/Main.swift",
                "replacements": [["oldText": "Hello", "newText": "Hi"]],
            ]
        )
        XCTAssertFalse(editResult.isError)
        let decodedEdit = try decodeStructured(IDEMCPEditFileResult.self, from: editResult)
        XCTAssertEqual(decodedEdit.replacementsApplied, 1)
        let updatedText = await MainActor.run { provider.files["src/Main.swift"] ?? "" }
        XCTAssertTrue(updatedText.contains("Hi, \\(name)"))

        // Disable edits dynamically -> tools disappear.
        await instance.apply(permissions: IDEMCPServerPermissions(allowEdits: false, allowBuilds: false))
        let afterDisable = Set(try await client.listTools().tools.map(\.name))
        XCTAssertFalse(afterDisable.contains("edit_file"))

        await client.disconnect()
        await instance.stop()
    }

    func testTaskManagerBuildExecutionAndCancellation() async throws {
        let provider = await MainActor.run {
            let fake = FakeMCPWorkspaceProvider()
            fake.buildDelayNanoseconds = 5_000_000_000 // 5s so we can cancel mid-flight
            return fake
        }

        let startedExpectation = expectation(description: "build started")
        await MainActor.run {
            provider.onBuildStarted = { startedExpectation.fulfill() }
        }

        let taskManager = TaskManager()
        let instance = try await IDEMCPServerFactory.makeInstance(
            provider: provider,
            permissions: IDEMCPServerPermissions(allowEdits: false, allowBuilds: true),
            taskManager: taskManager
        )
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await instance.server.start(transport: serverTransport)

        let client = Client(
            name: "task-test",
            version: "1.0.0",
            configuration: .init(
                protocolMode: .handshake,
                tasks: .init(
                    minimumPollInterval: .milliseconds(20),
                    maximumPollInterval: .milliseconds(200),
                    defaultPollInterval: .milliseconds(50),
                    augmentation: .whenSupported
                )
            )
        )
        _ = try await client.connect(transport: clientTransport)
        _ = try await client.listTools() // populate client tool cache so augmentation sees execution: .taskOptional

        let submission = try await client.submitToolCall(
            name: "run_build",
            arguments: ["tasks": ["assemble"]]
        )
        guard case .task(let handle) = submission else {
            XCTFail("Expected task-backed submission for run_build")
            await client.disconnect()
            await instance.stop()
            return
        }

        await fulfillment(of: [startedExpectation], timeout: 3.0)
        try await handle.cancel()

        // Allow cancellation to propagate into the provider's Task.sleep.
        let deadline = Date().addingTimeInterval(2.0)
        var cancelled = false
        while Date() < deadline {
            cancelled = await MainActor.run { provider.buildCancelled }
            if cancelled { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(cancelled, "Expected MCP tasks/cancel to cancel the underlying build task")

        let snapshot = try await handle.snapshot()
        XCTAssertEqual(snapshot.status, .cancelled)

        await client.disconnect()
        await instance.stop()
    }
}
