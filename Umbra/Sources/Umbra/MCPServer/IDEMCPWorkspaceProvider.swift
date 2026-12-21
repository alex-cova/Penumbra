import AgentKit
import EditorIntelligence
import Foundation
import GitIntelligence
import JavaIntelligence

/// Narrow `@MainActor` seam between Umbra's MCP server layer and live `IDEWorkspace` windows.
/// Kept free of `import MCP` so `AgentKit.MCPError` and `MCP.MCPError` never collide in the same file.
@MainActor
protocol IDEMCPWorkspaceProvider: Sendable {
    func listWorkspaces() async -> [IDEMCPWorkspaceSummary]
    func editorState(workspace: String?) async throws -> IDEMCPEditorState
    func readFile(workspace: String?, path: String, offset: Int?, limit: Int?) async throws -> IDEMCPFileReadResult
    func diagnostics(workspace: String?, path: String?, fresh: Bool) async throws -> IDEMCPDiagnosticsResult
    func findSymbol(workspace: String?, query: String, limit: Int) async throws -> IDEMCPFindSymbolResult
    func exploreSymbol(workspace: String?, name: String, path: String?, line: Int?) async throws -> IDEMCPExploreSymbolResult
    func goToDefinition(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?) async throws -> IDEMCPNavigationResult
    func findUsages(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?) async throws -> IDEMCPNavigationResult
    func hover(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?) async throws -> IDEMCPHoverResult
    func gitStatus(workspace: String?) async throws -> IDEMCPGitStatusResult
    func gitDiff(workspace: String?, path: String?, staged: Bool) async throws -> IDEMCPGitDiffResult
    func openFile(workspace: String?, path: String, line: Int?, column: Int?) async throws -> IDEMCPOpenFileResult
    func fileSuggestions(workspace: String?, query: String, limit: Int) async -> [String]
    func editFile(workspace: String?, path: String, replacements: [IDEMCPEditReplacement]) async throws -> IDEMCPEditFileResult
    func renameSymbol(workspace: String?, path: String, line: Int, symbol: String, occurrence: Int?, newName: String) async throws -> IDEMCPRenameResult
    func runBuild(
        workspace: String?,
        tasks: [String]?,
        options: [String],
        timeoutSeconds: Int?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult
    func runTests(
        workspace: String?,
        tests: [String],
        module: String?,
        options: [String],
        timeoutSeconds: Int?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult
}

/// Validates and canonicalizes file paths coming from MCP tool arguments or RFC 6570 resource
/// template variables before any file access.
enum IDEMCPPathValidator {
    /// Rejects NUL bytes, empty paths, and explicit `..` traversal components (including after
    /// percent-decoding in resource URIs).
    static func rejectSuspiciousPath(_ rawPath: String) throws {
        guard !rawPath.isEmpty else {
            throw IDEMCPWorkspaceError.invalidPath("Path must not be empty.")
        }
        guard !rawPath.contains("\0") else {
            throw IDEMCPWorkspaceError.invalidPath("Path contains a NUL byte.")
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw IDEMCPWorkspaceError.invalidPath("Path must not contain '..' traversal segments.")
        }
    }

    static func resolveInsideProject(
        rawPath: String,
        root: URL,
        secretPatterns: [GlobPattern],
        forWrite: Bool
    ) throws -> (url: URL, relativePath: String) {
        try rejectSuspiciousPath(rawPath)
        let jail = PathJail(root: root)
        let resolved: URL
        do {
            resolved = try jail.resolve(rawPath)
        } catch {
            throw IDEMCPWorkspaceError.invalidPath("Path '\(rawPath)' escapes the project root.")
        }
        let relative = jail.relativePath(of: resolved)
        guard !relative.isEmpty else {
            throw IDEMCPWorkspaceError.invalidPath("Path refers to the project root directory, not a file.")
        }
        if SecretFilePolicy.isLikelySecret(relative, extra: secretPatterns) {
            throw IDEMCPWorkspaceError.secretFileRefused(relative)
        }
        if forWrite, WriteProtection.default.isProtected(resolved, root: jail.root) {
            throw IDEMCPWorkspaceError.writeProtected(relative)
        }
        return (resolved, relative)
    }
}

/// Production `IDEMCPWorkspaceProvider` backed by `IDEWindowRegistry.shared` and each window's
/// `IDEWorkspace` + `IDEAgentBridge`.
@MainActor
final class IDEMCPWindowWorkspaceProvider: IDEMCPWorkspaceProvider {
    private static let defaultReadLimit = 400
    private static let maxReadLimit = 2_000
    private static let maxDiagnosticRows = 200
    private static let maxNavigationLocations = 100
    private static let maxHoverCharacters = 4_000
    private static let maxGitDiffFileCharacters = 12_000
    private static let maxGitDiffTotalCharacters = 60_000
    private static let defaultBuildTimeoutSeconds = 300
    private static let maxBuildTimeoutSeconds = 900

    init() {}

    // MARK: - Workspace lookup

    private func resolveWorkspace(_ query: String?) throws -> IDEWorkspace {
        let workspaces = IDEWindowRegistry.shared.workspaces
        guard !workspaces.isEmpty else {
            throw IDEMCPWorkspaceError.noWorkspaceOpen
        }
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            if let active = IDEWindowRegistry.shared.activeWorkspace {
                return active
            }
            return workspaces[0]
        }

        if let byID = workspaces.first(where: { $0.windowID.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return byID
        }

        let canonicalQuery = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        if let byPath = workspaces.first(where: {
            $0.project.rootURL?.standardizedFileURL.resolvingSymlinksInPath().path == canonicalQuery
        }) {
            return byPath
        }

        let byName = workspaces.filter {
            $0.project.rootURL?.lastPathComponent.caseInsensitiveCompare(trimmed) == .orderedSame
        }
        if byName.count == 1 {
            return byName[0]
        }

        let available = workspaces.map { ws -> String in
            let root = ws.project.rootURL?.path ?? "(no folder)"
            return "\(ws.windowID.uuidString) (\(root))"
        }
        throw IDEMCPWorkspaceError.workspaceNotFound(trimmed, available: available)
    }

    private func requireProjectRoot(for workspace: IDEWorkspace) throws -> URL {
        guard let root = workspace.project.rootURL else {
            throw IDEMCPWorkspaceError.noProjectRoot(workspace.windowID.uuidString)
        }
        return root
    }

    private func secretPatterns() -> [GlobPattern] {
        SecretFilePolicy.patterns(from: IDEAgentSettings.shared.secretFilePatterns)
    }

    private func readBufferOrDisk(url: URL, relativePath: String, in workspace: IDEWorkspace) throws -> (text: String, isDirty: Bool) {
        if let openText = workspace.openBufferText(for: url) {
            let dirty = workspace.unsavedBuffers()[url.standardizedFileURL.path] != nil
            return (openText, dirty)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw IDEMCPWorkspaceError.fileNotFound(relativePath)
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            return (text, false)
        } catch {
            throw IDEMCPWorkspaceError.operationFailed("Could not read UTF-8 text from '\(relativePath)': \(error.localizedDescription)")
        }
    }

    private func relativePath(of url: URL, root: URL) -> String? {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
    }

    // MARK: - Workspaces & Editor State

    func listWorkspaces() async -> [IDEMCPWorkspaceSummary] {
        let activeID = IDEWindowRegistry.shared.activeWorkspace?.windowID
        return IDEWindowRegistry.shared.workspaces.map { workspace in
            let root = workspace.project.rootURL
            let activeURL = workspace.workbench.activePane.selectedDocument?.url
            let activeFile = activeURL.map { workspace.agentEntry.relativePath($0) }
            let openCount = Set(workspace.workbench.allDocuments().compactMap { $0.url?.standardizedFileURL.path }).count
            return IDEMCPWorkspaceSummary(
                id: workspace.windowID.uuidString,
                name: root?.lastPathComponent ?? workspace.window?.title ?? "Untitled Window",
                projectRoot: root?.path,
                isActive: workspace.windowID == activeID,
                activeFile: activeFile,
                openFileCount: openCount,
                errorCount: workspace.problems.errorCount,
                warningCount: workspace.problems.warningCount
            )
        }
    }

    func editorState(workspace workspaceQuery: String?) async throws -> IDEMCPEditorState {
        let workspace = try resolveWorkspace(workspaceQuery)
        let bridge = IDEAgentBridge(workspace: workspace)
        let root = workspace.project.rootURL
        let activeFile = workspace.workbench.activePane.selectedDocument?.url.map {
            workspace.agentEntry.relativePath($0)
        }
        let selection = bridge.agentSelection().map { sel in
            IDEMCPSelectionInfo(
                path: sel.path,
                startLine: sel.startLine,
                endLine: sel.endLine,
                text: sel.text
            )
        }
        let openFiles = bridge.agentOpenFilePaths()
        let unsaved = workspace.unsavedBuffers()
        let dirtyFiles: [String] = unsaved.keys.map { path in
            let url = URL(fileURLWithPath: path)
            return workspace.agentEntry.relativePath(url)
        }.sorted()

        return IDEMCPEditorState(
            workspaceID: workspace.windowID.uuidString,
            projectRoot: root?.path,
            activeFile: activeFile,
            selection: selection,
            openFiles: openFiles,
            dirtyFiles: dirtyFiles,
            errorCount: workspace.problems.errorCount,
            warningCount: workspace.problems.warningCount
        )
    }

    // MARK: - File Reading

    func readFile(workspace workspaceQuery: String?, path: String, offset: Int?, limit: Int?) async throws -> IDEMCPFileReadResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let resolved = try IDEMCPPathValidator.resolveInsideProject(
            rawPath: path,
            root: root,
            secretPatterns: secretPatterns(),
            forWrite: false
        )
        let (text, isDirty) = try readBufferOrDisk(url: resolved.url, relativePath: resolved.relativePath, in: workspace)
        let allLines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let totalLines = allLines.count

        let startLine = max(1, offset ?? 1)
        let requestedLimit = min(max(1, limit ?? Self.defaultReadLimit), Self.maxReadLimit)

        if startLine > totalLines {
            return IDEMCPFileReadResult(
                workspaceID: workspace.windowID.uuidString,
                path: resolved.relativePath,
                totalLines: totalLines,
                startLine: startLine,
                endLine: totalLines,
                isDirty: isDirty,
                content: ""
            )
        }

        let endLine = min(totalLines, startLine + requestedLimit - 1)
        let slice = allLines[(startLine - 1)..<endLine]
        let numbered = slice.enumerated().map { idx, line in
            let number = startLine + idx
            let pad = String(repeating: " ", count: max(0, 6 - String(number).count))
            return "\(pad)\(number)\t\(line)"
        }.joined(separator: "\n")

        return IDEMCPFileReadResult(
            workspaceID: workspace.windowID.uuidString,
            path: resolved.relativePath,
            totalLines: totalLines,
            startLine: startLine,
            endLine: endLine,
            isDirty: isDirty,
            content: numbered
        )
    }

    // MARK: - Diagnostics

    func diagnostics(workspace workspaceQuery: String?, path: String?, fresh: Bool) async throws -> IDEMCPDiagnosticsResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let bridge = IDEAgentBridge(workspace: workspace)
        let root = workspace.project.rootURL
        let secrets = secretPatterns()

        var filterPath: String?
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let root {
                let resolved = try IDEMCPPathValidator.resolveInsideProject(
                    rawPath: path,
                    root: root,
                    secretPatterns: secrets,
                    forWrite: false
                )
                filterPath = resolved.relativePath
            } else {
                filterPath = path
            }
        }

        var notes: [String] = []
        var items: [IDEMCPDiagnosticItem] = []

        if fresh, let filterPath {
            let freshResult = await bridge.agentFreshProblems(relativePaths: [filterPath])
            if let unavailable = freshResult.unavailable {
                notes.append("Fresh diagnostics unavailable: \(unavailable)")
            }
            if !freshResult.problems.isEmpty {
                items = freshResult.problems.map {
                    IDEMCPDiagnosticItem(
                        path: $0.path,
                        line: $0.line,
                        severity: $0.severity,
                        source: $0.source,
                        message: $0.message
                    )
                }
            }
        }

        if items.isEmpty {
            let all = bridge.agentProblems()
                .filter { !SecretFilePolicy.isLikelySecret($0.path, extra: secrets) }
            let filtered = filterPath.map { target in
                all.filter { $0.path == target || $0.path.hasPrefix(target.hasSuffix("/") ? target : target + "/") }
            } ?? all
            items = filtered.map {
                IDEMCPDiagnosticItem(
                    path: $0.path,
                    line: $0.line,
                    severity: $0.severity,
                    source: $0.source,
                    message: $0.message
                )
            }
        }

        let truncatedCount = max(0, items.count - Self.maxDiagnosticRows)
        if truncatedCount > 0 {
            items = Array(items.prefix(Self.maxDiagnosticRows))
            notes.append("Truncated \(truncatedCount) additional diagnostics; pass `path` to narrow results.")
        }

        return IDEMCPDiagnosticsResult(
            workspaceID: workspace.windowID.uuidString,
            problems: items,
            truncatedCount: truncatedCount,
            notes: notes
        )
    }

    // MARK: - Symbol Intelligence & Navigation

    func findSymbol(workspace workspaceQuery: String?, query: String, limit: Int) async throws -> IDEMCPFindSymbolResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IDEMCPWorkspaceError.operationFailed("`query` must not be empty.")
        }
        let bridge = IDEAgentBridge(workspace: workspace)
        guard let search = bridge.agentSymbolSearch() else {
            throw IDEMCPWorkspaceError.navigationUnavailable(
                "Symbol search is only available in Java, Swift, TypeScript, or JavaScript projects."
            )
        }

        let clampedLimit = min(max(limit, 1), 50)
        let found = await search.symbols(matching: trimmed, exactName: false, limit: clampedLimit)
        let readiness = await search.indexReadiness()
        let secrets = secretPatterns()

        let filtered = found.filter { symbol in
            guard let rel = relativePath(of: symbol.fileURL, root: root) else { return true }
            return !SecretFilePolicy.isLikelySecret(rel, extra: secrets)
        }

        let pending = readiness.pending(for: filtered)
        let indexingNote: String? = pending.isEmpty
            ? nil
            : "Still indexing: \(IDEAgentIndexReadiness.describe(pending)). Results may be incomplete."

        let hits = filtered.map { sym -> IDEMCPSymbolHit in
            IDEMCPSymbolHit(
                name: sym.name,
                qualifiedName: sym.qualifiedName,
                kind: sym.kind,
                path: relativePath(of: sym.fileURL, root: root),
                line: sym.line,
                detail: sym.detail,
                movedSinceIndexing: sym.movedSinceIndexing
            )
        }

        var lines: [String] = []
        if let indexingNote { lines.append("[\(indexingNote)]") }
        if hits.isEmpty {
            lines.append("No project declarations match '\(trimmed)'.")
        } else {
            for hit in hits {
                let loc = hit.path.map { p in hit.line.map { "\(p):\($0)" } ?? p } ?? "(outside project)"
                let detail = hit.detail.map { $0.hasPrefix("(") || $0.hasPrefix(":") ? $0 : " \($0)" } ?? ""
                lines.append("\(loc): \(hit.kind) \(hit.qualifiedName)\(detail)")
            }
        }

        return IDEMCPFindSymbolResult(
            workspaceID: workspace.windowID.uuidString,
            symbols: hits,
            indexingNote: indexingNote,
            text: lines.joined(separator: "\n")
        )
    }

    func exploreSymbol(
        workspace workspaceQuery: String?,
        name: String,
        path: String?,
        line: Int?
    ) async throws -> IDEMCPExploreSymbolResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        guard let search = bridge.agentSymbolSearch(), let navigator = bridge.agentJavaNavigator() else {
            throw IDEMCPWorkspaceError.navigationUnavailable(
                "Symbol exploration is only available in Java, Swift, TypeScript, or JavaScript projects."
            )
        }

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let simple = trimmed.split(separator: ".").last.map(String.init) ?? ""
        guard !simple.isEmpty else {
            throw IDEMCPWorkspaceError.operationFailed("`name` must not be empty.")
        }

        let secrets = secretPatterns()
        var matches = await search.symbols(matching: simple, exactName: true, limit: 100)
            .filter { sym in
                guard let rel = relativePath(of: sym.fileURL, root: root) else { return true }
                return !SecretFilePolicy.isLikelySecret(rel, extra: secrets)
            }
        if trimmed.contains(".") {
            matches = matches.filter { $0.qualifiedName == trimmed || $0.qualifiedName.hasSuffix("." + trimmed) }
        }
        if let path, !path.isEmpty {
            let resolved = try IDEMCPPathValidator.resolveInsideProject(
                rawPath: path, root: root, secretPatterns: secrets, forWrite: false
            )
            matches = matches.filter { relativePath(of: $0.fileURL, root: root) == resolved.relativePath }
        }
        if let line {
            matches = matches.filter { $0.line == line }
        }

        let readiness = await search.indexReadiness()
        if matches.isEmpty {
            let waiting = readiness.pending(forLanguage: nil)
            let message = waiting.isEmpty
                ? "No project declaration is named '\(trimmed)'. Try `find_symbol` with part of the name."
                : "Nothing found yet: still indexing \(IDEAgentIndexReadiness.describe(waiting))."
            return IDEMCPExploreSymbolResult(
                workspaceID: workspace.windowID.uuidString,
                name: trimmed,
                text: message
            )
        }

        if matches.count > 1 {
            var lines = ["\(matches.count) declarations match '\(trimmed)'. Call `explore_symbol` again with `path` and `line` to pick one:"]
            for sym in matches.prefix(20) {
                let loc = relativePath(of: sym.fileURL, root: root).map { p in sym.line.map { "\(p):\($0)" } ?? p } ?? "(outside project)"
                lines.append("\(loc): \(sym.kind) \(sym.qualifiedName)")
            }
            return IDEMCPExploreSymbolResult(
                workspaceID: workspace.windowID.uuidString,
                name: trimmed,
                text: lines.joined(separator: "\n")
            )
        }

        let symbol = matches[0]
        var out: [String] = []
        let language = IDEAgentSourceLanguage.identifier(forPath: symbol.fileURL.path)
        let waiting = readiness.pending(forLanguage: language)
        if !waiting.isEmpty {
            out.append("[Still indexing: \(IDEAgentIndexReadiness.describe(waiting)). Results may be incomplete.]")
        }

        guard let offset = symbol.utf16Offset,
              let nameLine = symbol.line,
              let source = await search.liveText(of: symbol.fileURL),
              let rel = relativePath(of: symbol.fileURL, root: root)
        else {
            out.append("\(symbol.kind) \(symbol.qualifiedName)")
            return IDEMCPExploreSymbolResult(
                workspaceID: workspace.windowID.uuidString,
                name: symbol.qualifiedName,
                text: out.joined(separator: "\n")
            )
        }

        out.append("\(symbol.qualifiedName) — \(symbol.kind) — \(rel):\(nameLine)")
        let lineIndex = IDEAgentLineIndex(source)
        let allLines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let roots = await search.structure(file: symbol.fileURL, source: source)
        let node = StructureNode.path(toNameAt: offset, in: roots)?.last

        let start = node.map { min(lineIndex.line(at: $0.bodyRange.lowerBound), nameLine) } ?? nameLine
        var end: Int
        if let node, !symbol.isType {
            end = max(lineIndex.line(at: max(node.bodyRange.upperBound - 1, node.bodyRange.lowerBound)), nameLine)
        } else {
            end = min(allLines.count, start + 11)
        }
        if end - start + 1 > 40 {
            end = start + 39
        }
        out.append("")
        out.append("Declaration (\(rel):\(start)-\(min(end, allLines.count))):")
        for number in start...max(start, min(end, allLines.count)) where number <= allLines.count {
            let pad = String(repeating: " ", count: max(0, 6 - String(number).count))
            out.append("\(pad)\(number)\t\(allLines[number - 1])")
        }

        if symbol.isType, let node, !node.children.isEmpty {
            out.append("")
            out.append("Members (\(node.children.count)):")
            for child in node.children.prefix(60) {
                out.append("\(rel):\(lineIndex.line(at: child.nameRange.lowerBound)): \(child.kind.rawValue) \(child.title)")
            }
        }

        async let implementationsTask = navigator.implementations(file: symbol.fileURL, source: source, utf16Offset: offset)
        async let usagesTask = navigator.usages(file: symbol.fileURL, source: source, utf16Offset: offset)
        let (implementations, usages) = await (implementationsTask, usagesTask)

        if !implementations.isEmpty {
            out.append("")
            out.append("Implementations (\(implementations.count)):")
            for loc in implementations.prefix(20) {
                let p = loc.fileURL.flatMap { relativePath(of: $0, root: root) } ?? "(library)"
                out.append("\(p):\(loc.line): \(loc.label)")
            }
        }

        out.append("")
        if usages.isEmpty {
            out.append("Usages: none found.")
        } else {
            out.append("Usages (\(usages.count)):")
            for loc in usages.prefix(25) {
                let p = loc.fileURL.flatMap { relativePath(of: $0, root: root) } ?? "(library)"
                out.append("\(p):\(loc.line): \(loc.label)")
            }
        }

        return IDEMCPExploreSymbolResult(
            workspaceID: workspace.windowID.uuidString,
            name: symbol.qualifiedName,
            text: out.joined(separator: "\n")
        )
    }

    private func resolveSymbolOffset(
        workspace: IDEWorkspace,
        root: URL,
        path: String,
        line: Int,
        symbol: String,
        occurrence: Int?
    ) throws -> (url: URL, relativePath: String, source: String, offset: Int) {
        let resolved = try IDEMCPPathValidator.resolveInsideProject(
            rawPath: path,
            root: root,
            secretPatterns: secretPatterns(),
            forWrite: false
        )
        guard IDEAgentSourceLanguage.identifier(forPath: resolved.relativePath) != nil else {
            throw IDEMCPWorkspaceError.navigationUnavailable(
                "Symbol intelligence works on Java, Swift, TypeScript, and JavaScript files; '\(resolved.relativePath)' is not supported."
            )
        }
        let (source, _) = try readBufferOrDisk(url: resolved.url, relativePath: resolved.relativePath, in: workspace)
        let offset: Int
        do {
            offset = try IDEAgentSymbolLocator.offset(in: source, line: line, symbol: symbol, occurrence: occurrence)
        } catch {
            throw IDEMCPWorkspaceError.operationFailed(error.localizedDescription)
        }
        return (resolved.url, resolved.relativePath, source, offset)
    }

    private func renderLocations(
        _ locations: [IDEAgentCodeLocation],
        root: URL,
        workspace: IDEWorkspace,
        emptyMessage: String
    ) -> (hits: [IDEMCPLocationHit], text: String) {
        let bridge = IDEAgentBridge(workspace: workspace)
        let secrets = secretPatterns()
        let filtered = locations.filter { loc in
            guard let url = loc.fileURL, let rel = relativePath(of: url, root: root) else { return true }
            return !SecretFilePolicy.isLikelySecret(rel, extra: secrets)
        }
        guard !filtered.isEmpty else {
            return ([], emptyMessage)
        }
        var hits: [IDEMCPLocationHit] = []
        var lines: [String] = []
        for loc in filtered.prefix(Self.maxNavigationLocations) {
            let rel = loc.fileURL.flatMap { relativePath(of: $0, root: root) }
            hits.append(IDEMCPLocationHit(
                path: rel,
                line: loc.line,
                label: loc.label,
                kind: loc.kind,
                isAmbiguous: loc.isAmbiguous
            ))
            if let url = loc.fileURL, let rel {
                let snippet = bridge.agentLineText(url: url, line: loc.line)?.trimmingCharacters(in: .whitespaces) ?? loc.label
                lines.append("\(rel):\(loc.line): \(snippet)")
            } else {
                lines.append("(library) \(loc.label)")
            }
        }
        if filtered.count > Self.maxNavigationLocations {
            lines.append("… and \(filtered.count - Self.maxNavigationLocations) more.")
        }
        return (hits, lines.joined(separator: "\n"))
    }

    func goToDefinition(
        workspace workspaceQuery: String?,
        path: String,
        line: Int,
        symbol: String,
        occurrence: Int?
    ) async throws -> IDEMCPNavigationResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        guard let navigator = bridge.agentJavaNavigator() else {
            throw IDEMCPWorkspaceError.navigationUnavailable("Code navigation is not active for this workspace.")
        }
        let query = try resolveSymbolOffset(
            workspace: workspace, root: root, path: path, line: line, symbol: symbol, occurrence: occurrence
        )
        let found = await navigator.definitions(file: query.url, source: query.source, utf16Offset: query.offset)
        let rendered = renderLocations(
            found,
            root: root,
            workspace: workspace,
            emptyMessage: "No definition found for '\(symbol)'."
        )
        return IDEMCPNavigationResult(
            workspaceID: workspace.windowID.uuidString,
            locations: rendered.hits,
            text: rendered.text
        )
    }

    func findUsages(
        workspace workspaceQuery: String?,
        path: String,
        line: Int,
        symbol: String,
        occurrence: Int?
    ) async throws -> IDEMCPNavigationResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        guard let navigator = bridge.agentJavaNavigator() else {
            throw IDEMCPWorkspaceError.navigationUnavailable("Code navigation is not active for this workspace.")
        }
        let query = try resolveSymbolOffset(
            workspace: workspace, root: root, path: path, line: line, symbol: symbol, occurrence: occurrence
        )
        let found = await navigator.usages(file: query.url, source: query.source, utf16Offset: query.offset)
        let rendered = renderLocations(
            found,
            root: root,
            workspace: workspace,
            emptyMessage: "No usages found for '\(symbol)'."
        )
        return IDEMCPNavigationResult(
            workspaceID: workspace.windowID.uuidString,
            locations: rendered.hits,
            text: rendered.text
        )
    }

    func hover(
        workspace workspaceQuery: String?,
        path: String,
        line: Int,
        symbol: String,
        occurrence: Int?
    ) async throws -> IDEMCPHoverResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        guard let engine = bridge.agentHoverEngine() else {
            throw IDEMCPWorkspaceError.navigationUnavailable("Hover intelligence is not active for this workspace.")
        }
        let query = try resolveSymbolOffset(
            workspace: workspace, root: root, path: path, line: line, symbol: symbol, occurrence: occurrence
        )
        let position = IDEEngineAgentNavigator.position(in: query.source, utf16Offset: query.offset)
        let range = TextRange(start: position, end: position)
        let document = EditorIntelligence.Document(
            url: query.url,
            displayName: query.url.lastPathComponent,
            contentSnapshot: TextSnapshot(version: 0, text: query.source),
            selection: Selection(range: range),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 0, height: 0),
            languageIdentifier: IDEAgentSourceLanguage.identifier(forPath: query.relativePath)
        )
        let hoverContext = HoverContext(
            document: document,
            cursor: Cursor(position: position),
            selection: Selection(range: range),
            trigger: .manual
        )
        var contents = await engine.hover(context: hoverContext)?.contents
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let text = contents, text.count > Self.maxHoverCharacters {
            contents = String(text.prefix(Self.maxHoverCharacters)) + "…"
        }
        let display = (contents?.isEmpty == false)
            ? contents!
            : "No hover documentation found for '\(symbol)'."
        return IDEMCPHoverResult(
            workspaceID: workspace.windowID.uuidString,
            symbol: symbol,
            contents: (contents?.isEmpty == false) ? contents : nil,
            text: display
        )
    }

    // MARK: - Git

    private func makeGitSource(for workspace: IDEWorkspace, root: URL) -> IDEAgentGitSource {
        let bridge = IDEAgentBridge(workspace: workspace)
        return IDEAgentGitSource(
            projectRoot: root,
            secretPatterns: secretPatterns(),
            unsavedBuffers: {
                await MainActor.run { bridge.agentUnsavedBuffers() }
            },
            runner: bridge.agentGitRunner()
        )
    }

    func gitStatus(workspace workspaceQuery: String?) async throws -> IDEMCPGitStatusResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let source = makeGitSource(for: workspace, root: root)
        let snapshot: IDEAgentGitSource.Snapshot
        do {
            snapshot = try await source.snapshot()
        } catch {
            throw IDEMCPWorkspaceError.gitUnavailable(error.localizedDescription)
        }
        let dirty = await source.dirtyPaths()
        let items = snapshot.changes.prefix(200).map { change in
            IDEMCPGitChangeItem(
                path: change.path,
                indexStatus: change.entry.isUntracked ? "?" : String(change.entry.indexCode),
                worktreeStatus: change.entry.isUntracked ? "?" : String(change.entry.worktreeCode),
                isDirtyBuffer: dirty.contains(change.path)
            )
        }
        var lines = ["Branch: \(snapshot.branch ?? "(detached or unknown)")"]
        if items.isEmpty {
            lines.append("Working tree clean.")
        } else {
            for item in items {
                lines.append("\(item.indexStatus)\(item.worktreeStatus) \(item.path)" + (item.isDirtyBuffer ? " (unsaved buffer)" : ""))
            }
        }
        let dirtySorted = dirty.sorted()
        if !dirtySorted.isEmpty {
            lines.append("Unsaved in editor: \(dirtySorted.joined(separator: ", "))")
        }
        return IDEMCPGitStatusResult(
            workspaceID: workspace.windowID.uuidString,
            branch: snapshot.branch,
            changes: items,
            dirtyOpenFiles: dirtySorted,
            text: lines.joined(separator: "\n")
        )
    }

    func gitDiff(workspace workspaceQuery: String?, path: String?, staged: Bool) async throws -> IDEMCPGitDiffResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let source = makeGitSource(for: workspace, root: root)

        var filterPath: String?
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resolved = try IDEMCPPathValidator.resolveInsideProject(
                rawPath: path, root: root, secretPatterns: secretPatterns(), forWrite: false
            )
            filterPath = resolved.relativePath
        }

        let snapshot: IDEAgentGitSource.Snapshot
        do {
            snapshot = try await source.snapshot()
        } catch {
            throw IDEMCPWorkspaceError.gitUnavailable(error.localizedDescription)
        }

        var changes = await source.expandingUntrackedFolders(snapshot.changes, in: snapshot)
        if let filterPath {
            changes = changes.filter { $0.path == filterPath || $0.path.hasPrefix(filterPath.hasSuffix("/") ? filterPath : filterPath + "/") }
            if changes.isEmpty {
                return IDEMCPGitDiffResult(workspaceID: workspace.windowID.uuidString, diff: "No changes in \(filterPath).", truncated: false)
            }
        }
        if staged {
            changes = changes.filter { !$0.entry.isUntracked && $0.entry.indexCode != " " }
        }
        let hidden = changes.filter { source.isProtected($0.path) }.map(\.path)
        changes = changes.filter { !source.isProtected($0.path) }
        if changes.isEmpty && hidden.isEmpty {
            return IDEMCPGitDiffResult(
                workspaceID: workspace.windowID.uuidString,
                diff: staged ? "Nothing is staged." : "No changes.",
                truncated: false
            )
        }

        let prefix = source.projectPrefix(in: snapshot.repository)
        var sections: [String] = []
        var total = 0
        var truncated = false
        for change in changes {
            if Task.isCancelled { throw CancellationError() }
            if total >= Self.maxGitDiffTotalCharacters {
                truncated = true
                continue
            }
            let repoPath = prefix + change.path
            var diff: String
            do {
                diff = staged
                    ? try await snapshot.repository.stagedDiff(path: repoPath)
                    : try await snapshot.repository.workingTreeDiff(path: repoPath, isUntracked: change.entry.isUntracked)
            } catch {
                sections.append("[\(change.path): could not be diffed: \(error.localizedDescription)]")
                continue
            }
            if diff.isEmpty { continue }
            if diff.count > Self.maxGitDiffFileCharacters {
                truncated = true
                diff = String(diff.prefix(Self.maxGitDiffFileCharacters)) + "\n… [truncated]"
            }
            total += diff.count
            sections.append(diff.hasSuffix("\n") ? String(diff.dropLast()) : diff)
        }
        if !hidden.isEmpty {
            sections.append("[Not shown, protected secret files: \(hidden.joined(separator: ", "))]")
        }
        let dirty = await source.dirtyPaths().intersection(snapshot.changes.map(\.path))
        if !dirty.isEmpty {
            sections.append("[Unsaved edits in the editor are not part of this diff: \(dirty.sorted().joined(separator: ", "))]")
        }
        return IDEMCPGitDiffResult(
            workspaceID: workspace.windowID.uuidString,
            diff: sections.isEmpty ? "No changes." : sections.joined(separator: "\n"),
            truncated: truncated
        )
    }

    // MARK: - Open File & Suggestions

    func openFile(workspace workspaceQuery: String?, path: String, line: Int?, column: Int?) async throws -> IDEMCPOpenFileResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let resolved = try IDEMCPPathValidator.resolveInsideProject(
            rawPath: path, root: root, secretPatterns: secretPatterns(), forWrite: false
        )
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw IDEMCPWorkspaceError.fileNotFound(resolved.relativePath)
        }
        let bridge = IDEAgentBridge(workspace: workspace)
        do {
            try await bridge.agentShowFile(relativePath: resolved.relativePath, line: line, column: column)
        } catch {
            throw IDEMCPWorkspaceError.operationFailed(error.localizedDescription)
        }
        return IDEMCPOpenFileResult(
            workspaceID: workspace.windowID.uuidString,
            path: resolved.relativePath,
            line: line,
            column: column
        )
    }

    func fileSuggestions(workspace workspaceQuery: String?, query: String, limit: Int) async -> [String] {
        guard let workspace = try? resolveWorkspace(workspaceQuery) else { return [] }
        let bridge = IDEAgentBridge(workspace: workspace)
        let secrets = secretPatterns()
        return bridge.agentFileSuggestions(query: query, limit: min(max(limit, 1), 100))
            .filter { !SecretFilePolicy.isLikelySecret($0, extra: secrets) }
    }

    // MARK: - Opt-in Edits & Refactoring

    func editFile(
        workspace workspaceQuery: String?,
        path: String,
        replacements: [IDEMCPEditReplacement]
    ) async throws -> IDEMCPEditFileResult {
        guard !replacements.isEmpty else {
            throw IDEMCPWorkspaceError.editFailed("`replacements` must contain at least one replacement.")
        }
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let resolved = try IDEMCPPathValidator.resolveInsideProject(
            rawPath: path, root: root, secretPatterns: secretPatterns(), forWrite: true
        )
        let (before, _) = try readBufferOrDisk(url: resolved.url, relativePath: resolved.relativePath, in: workspace)

        let (after, appliedCount) = try Self.applyReplacements(replacements, to: before)
        let minimalEdit = Self.minimalReplacementEdit(from: before, to: after)

        let bridge = IDEAgentBridge(workspace: workspace)
        let group = UUID()
        do {
            try await bridge.agentReplaceText(relativePath: resolved.relativePath, expecting: before, edits: [minimalEdit])
            bridge.agentRecordWrite(
                path: resolved.relativePath,
                before: before,
                after: after,
                source: .agent(tab: "MCP", prompt: "edit_file"),
                group: group
            )
        } catch {
            throw IDEMCPWorkspaceError.editFailed("Failed to apply edit to '\(resolved.relativePath)': \(error.localizedDescription)")
        }

        let diagnosticsNote = await bridge.agentProblemsAfterEdit(relativePaths: [resolved.relativePath], timeout: 1.5)
        return IDEMCPEditFileResult(
            workspaceID: workspace.windowID.uuidString,
            path: resolved.relativePath,
            replacementsApplied: appliedCount,
            diagnosticsNote: diagnosticsNote
        )
    }

    static func applyReplacements(
        _ replacements: [IDEMCPEditReplacement],
        to source: String
    ) throws -> (after: String, appliedCount: Int) {
        var current = source
        var totalApplied = 0
        for (index, item) in replacements.enumerated() {
            guard !item.oldText.isEmpty else {
                throw IDEMCPWorkspaceError.editFailed("Replacement #\(index + 1) has an empty `oldText`.")
            }
            var occurrences: [Range<String.Index>] = []
            var searchStart = current.startIndex
            while let range = current.range(of: item.oldText, range: searchStart..<current.endIndex) {
                occurrences.append(range)
                searchStart = range.upperBound
            }
            guard !occurrences.isEmpty else {
                throw IDEMCPWorkspaceError.editFailed("Replacement #\(index + 1): `oldText` was not found in the file.")
            }
            if item.replaceAll == true {
                current = current.replacingOccurrences(of: item.oldText, with: item.newText)
                totalApplied += occurrences.count
            } else {
                guard occurrences.count == 1 else {
                    throw IDEMCPWorkspaceError.editFailed(
                        "Replacement #\(index + 1): `oldText` matched \(occurrences.count) times. Provide more surrounding context or set `replaceAll: true`."
                    )
                }
                current.replaceSubrange(occurrences[0], with: item.newText)
                totalApplied += 1
            }
        }
        return (current, totalApplied)
    }

    /// Computes a single UTF-16 `AgentTextEdit` covering the minimal changed span between `before`
    /// and `after`, keeping undo and Local History atomic.
    private static func minimalReplacementEdit(from before: String, to after: String) -> AgentTextEdit {
        let oldNS = before as NSString
        let newNS = after as NSString
        let minLen = min(oldNS.length, newNS.length)
        var prefix = 0
        while prefix < minLen, oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minLen - prefix),
              oldNS.character(at: oldNS.length - 1 - suffix) == newNS.character(at: newNS.length - 1 - suffix) {
            suffix += 1
        }
        let replacedLength = oldNS.length - prefix - suffix
        let replacement = newNS.substring(with: NSRange(location: prefix, length: newNS.length - prefix - suffix))
        return AgentTextEdit(location: prefix, length: replacedLength, replacement: replacement)
    }

    func renameSymbol(
        workspace workspaceQuery: String?,
        path: String,
        line: Int,
        symbol: String,
        occurrence: Int?,
        newName: String
    ) async throws -> IDEMCPRenameResult {
        let trimmedNewName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNewName.isEmpty else {
            throw IDEMCPWorkspaceError.editFailed("`newName` must not be empty.")
        }
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        guard let renamer = bridge.agentRenameProvider() else {
            throw IDEMCPWorkspaceError.navigationUnavailable("Rename refactoring is not available for this workspace.")
        }
        let query = try resolveSymbolOffset(
            workspace: workspace, root: root, path: path, line: line, symbol: symbol, occurrence: occurrence
        )

        let position = IDEEngineAgentNavigator.position(in: query.source, utf16Offset: query.offset)
        let range = TextRange(start: position, end: position)
        let document = EditorIntelligence.Document(
            url: query.url,
            displayName: query.url.lastPathComponent,
            contentSnapshot: TextSnapshot(version: 0, text: query.source),
            selection: Selection(range: range),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 0, height: 0),
            languageIdentifier: IDEAgentSourceLanguage.identifier(forPath: query.relativePath)
        )
        let navContext = NavigationContext(
            document: document,
            cursor: Cursor(position: position),
            selection: Selection(range: range),
            trigger: .idle,
            kind: .references
        )

        guard let target = await renamer.prepareRename(navContext) else {
            throw IDEMCPWorkspaceError.editFailed("'\(symbol)' cannot be renamed at \(query.relativePath):\(line).")
        }
        if target.currentName == trimmedNewName {
            return IDEMCPRenameResult(
                workspaceID: workspace.windowID.uuidString,
                symbol: symbol,
                newName: trimmedNewName,
                filesChanged: [],
                occurrencesRenamed: 0,
                skipped: [],
                text: "'\(symbol)' is already named '\(trimmedNewName)'; nothing to do."
            )
        }
        if let problem = target.validate(trimmedNewName) {
            throw IDEMCPWorkspaceError.editFailed(problem)
        }

        let plan: RenamePlan
        do {
            plan = try await renamer.rename(navContext, to: trimmedNewName)
        } catch {
            throw IDEMCPWorkspaceError.editFailed(error.localizedDescription)
        }
        if let blocking = plan.blockingError {
            throw IDEMCPWorkspaceError.editFailed(blocking)
        }
        if !plan.fileRenames.isEmpty || !plan.fileDeletions.isEmpty || !plan.fileCreations.isEmpty {
            throw IDEMCPWorkspaceError.editFailed(
                "Renaming '\(symbol)' requires moving or deleting files, which MCP rename does not apply automatically."
            )
        }

        let secrets = secretPatterns()
        let jail = PathJail(root: root)
        var changes: [URL: [TextEdit]] = [:]
        var changedRelativePaths: [String] = []
        var occurrencesRenamed = 0
        var skipped: [String] = []

        var orderedURLs: [URL] = []
        for url in plan.entries.map(\.url) where !orderedURLs.contains(url) {
            orderedURLs.append(url)
        }

        for url in orderedURLs {
            guard let rel = relativePath(of: url, root: root) else {
                skipped.append("\(url.lastPathComponent) is outside the project and was skipped")
                continue
            }
            if SecretFilePolicy.isLikelySecret(rel, extra: secrets) {
                skipped.append("\(rel) is a protected secret file and was skipped")
                continue
            }
            if WriteProtection.default.isProtected(url, root: jail.root) {
                skipped.append("\(rel) is write-protected and was skipped")
                continue
            }
            let selectedEntries = plan.entries.filter { $0.url == url && $0.isSelectedByDefault }
            if selectedEntries.isEmpty { continue }

            let (text, _) = try readBufferOrDisk(url: url, relativePath: rel, in: workspace)
            let ns = text as NSString
            var agentEdits: [AgentTextEdit] = []
            for entry in selectedEntries {
                let start = entry.range.start.utf16Offset
                let end = entry.range.end.utf16Offset
                guard start >= 0, end >= start, end <= ns.length,
                      ns.substring(with: NSRange(location: start, length: end - start)) == entry.oldText
                else {
                    throw IDEMCPWorkspaceError.editFailed(
                        "'\(rel)' changed while computing the rename. Retry `rename_symbol`."
                    )
                }
                agentEdits.append(AgentTextEdit(location: start, length: end - start, replacement: entry.newText))
            }
            agentEdits.sort { $0.location < $1.location }
            let textEdits = try IDEAgentEditTranslator.textEdits(agentEdits, in: text)
            changes[url] = textEdits
            changedRelativePaths.append(rel)
            occurrencesRenamed += textEdits.count
        }

        for entry in plan.entries where !entry.isSelectedByDefault {
            let whereStr = relativePath(of: entry.url, root: root) ?? entry.url.lastPathComponent
            skipped.append("\(whereStr): skipped ambiguous or read-only occurrence")
        }

        guard !changes.isEmpty else {
            return IDEMCPRenameResult(
                workspaceID: workspace.windowID.uuidString,
                symbol: symbol,
                newName: trimmedNewName,
                filesChanged: [],
                occurrencesRenamed: 0,
                skipped: skipped,
                text: "No occurrences of '\(symbol)' were eligible to rename."
            )
        }

        for url in changes.keys {
            workspace.problems.noteAgentEdit(of: url)
        }
        let edit = WorkspaceEdit(changes: changes, title: "Rename \(symbol) to \(trimmedNewName)")
        let applyResult = await workspace.refactorings.apply(edit)
        if !applyResult.failures.isEmpty {
            let details = applyResult.failures.map { "\($0.key.lastPathComponent): \($0.value)" }.joined(separator: "; ")
            throw IDEMCPWorkspaceError.editFailed("Rename failed on some files: \(details)")
        }

        let summary = "Renamed '\(symbol)' to '\(trimmedNewName)': \(occurrencesRenamed) occurrence(s) across \(changedRelativePaths.count) file(s)."
        return IDEMCPRenameResult(
            workspaceID: workspace.windowID.uuidString,
            symbol: symbol,
            newName: trimmedNewName,
            filesChanged: changedRelativePaths,
            occurrencesRenamed: occurrencesRenamed,
            skipped: skipped,
            text: ([summary] + skipped).joined(separator: "\n")
        )
    }

    // MARK: - Opt-in Builds & Tests

    func runBuild(
        workspace workspaceQuery: String?,
        tasks: [String]?,
        options: [String],
        timeoutSeconds: Int?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        let timeout = TimeInterval(min(max(timeoutSeconds ?? Self.defaultBuildTimeoutSeconds, 10), Self.maxBuildTimeoutSeconds))

        if bridge.agentIsGradleProject {
            let resolvedTasks = (tasks?.isEmpty == false) ? tasks! : ["build"]
            return try await executeGradle(
                workspace: workspace,
                root: root,
                bridge: bridge,
                tasks: resolvedTasks,
                options: options,
                timeout: timeout,
                onProgress: onProgress
            )
        }
        if bridge.agentIsMavenProject {
            let resolvedGoals = (tasks?.isEmpty == false) ? tasks! : ["test-compile"]
            return try await executeMaven(
                workspace: workspace,
                root: root,
                bridge: bridge,
                goals: resolvedGoals,
                options: options,
                timeout: timeout,
                onProgress: onProgress
            )
        }
        let knownTasks = bridge.agentProjectTaskNames()
        guard let requestedTask = tasks?.first ?? knownTasks.first else {
            throw IDEMCPWorkspaceError.buildUnavailable(
                "No Gradle, Maven, or runnable project system tasks were detected in this workspace."
            )
        }
        await onProgress?("Starting project task \(requestedTask)…")
        let output = await bridge.agentRunProjectTask(requestedTask)
        return IDEMCPBuildResult(
            workspaceID: workspace.windowID.uuidString,
            system: workspace.projectSystems.active?.displayName ?? "Project",
            commandLine: requestedTask,
            succeeded: !output.hasPrefix("Unknown task") && !output.hasPrefix("This folder has no project tasks"),
            exitCode: nil,
            timedOut: false,
            cancelled: false,
            summary: output
        )
    }

    func runTests(
        workspace workspaceQuery: String?,
        tests: [String],
        module: String?,
        options: [String],
        timeoutSeconds: Int?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult {
        let workspace = try resolveWorkspace(workspaceQuery)
        let root = try requireProjectRoot(for: workspace)
        let bridge = IDEAgentBridge(workspace: workspace)
        let timeout = TimeInterval(min(max(timeoutSeconds ?? Self.defaultBuildTimeoutSeconds, 10), Self.maxBuildTimeoutSeconds))
        let trimmedModule = module?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if bridge.agentIsGradleProject {
            let task = trimmedModule.isEmpty
                ? "test"
                : (trimmedModule.hasSuffix(":") ? trimmedModule : trimmedModule + ":") + "test"
            let extra = tests.flatMap { ["--tests", $0] } + options
            return try await executeGradle(
                workspace: workspace,
                root: root,
                bridge: bridge,
                tasks: [task],
                options: extra,
                timeout: timeout,
                onProgress: onProgress
            )
        }

        if bridge.agentIsMavenProject {
            var extra = trimmedModule.isEmpty ? [] : ["-pl", trimmedModule, "-am"]
            if !tests.isEmpty {
                extra += ["-Dtest=" + tests.joined(separator: ","), "-Dsurefire.failIfNoSpecifiedTests=false"]
            }
            extra += options
            return try await executeMaven(
                workspace: workspace,
                root: root,
                bridge: bridge,
                goals: ["test"],
                options: extra,
                timeout: timeout,
                onProgress: onProgress
            )
        }

        throw IDEMCPWorkspaceError.buildUnavailable(
            "Test execution via MCP currently requires an active Gradle or Maven project in the workspace."
        )
    }

    private func executeGradle(
        workspace: IDEWorkspace,
        root: URL,
        bridge: IDEAgentBridge,
        tasks: [String],
        options: [String],
        timeout: TimeInterval,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult {
        let commandLine = (["gradle"] + tasks + options).joined(separator: " ")
        await onProgress?("Running \(commandLine)…")
        bridge.agentRevealGradle()
        let started = Date()

        let outcome = await withTaskCancellationHandler {
            await bridge.agentRunGradle(tasks: tasks, options: options, timeout: timeout)
        } onCancel: {
            Task { @MainActor in
                bridge.agentCancelGradle()
            }
        }

        var input = IDEGradleSummary.Input(
            commandLine: commandLine,
            projectRoot: root,
            exitCode: nil,
            stdout: "",
            stderr: "",
            duration: Date().timeIntervalSince(started)
        )
        var exitCode: Int?
        var timedOut = false
        var cancelled = false
        switch outcome {
        case .notStarted(let reason), .failed(let reason):
            throw IDEMCPWorkspaceError.buildUnavailable(reason)
        case .finished(let result):
            exitCode = Int(result.exitCode)
            input.exitCode = result.exitCode
            input.stdout = result.stdout
            input.stderr = result.stderr
        case .timedOut(let partial):
            timedOut = true
            input.timedOut = true
            input.stdout = partial.stdout
            input.stderr = partial.stderr
        case .cancelled(let partial):
            cancelled = true
            input.cancelled = true
            input.stdout = partial?.stdout ?? ""
            input.stderr = partial?.stderr ?? ""
        }

        let directories = IDEGradleSummary.freshTestReportDirectories(under: root, since: started)
        if !directories.isEmpty {
            input.tests = JUnitXMLReportParser.parseReports(in: directories, projectRoot: root)
        } else if input.stdout.contains("tests completed") || input.stderr.contains("tests completed") {
            input.tests = JUnitXMLReportParser.parseGradleSummary(input.stdout + "\n" + input.stderr)
        }

        return IDEMCPBuildResult(
            workspaceID: workspace.windowID.uuidString,
            system: "Gradle",
            commandLine: commandLine,
            succeeded: exitCode == 0 && !timedOut && !cancelled,
            exitCode: exitCode,
            timedOut: timedOut,
            cancelled: cancelled,
            summary: IDEGradleSummary.make(input)
        )
    }

    private func executeMaven(
        workspace: IDEWorkspace,
        root: URL,
        bridge: IDEAgentBridge,
        goals: [String],
        options: [String],
        timeout: TimeInterval,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> IDEMCPBuildResult {
        let commandLine = (["mvn"] + goals + options).joined(separator: " ")
        await onProgress?("Running \(commandLine)…")
        bridge.agentRevealMaven()
        let started = Date()

        let outcome = await withTaskCancellationHandler {
            await bridge.agentRunMaven(goals: goals, options: options, timeout: timeout)
        } onCancel: {
            Task { @MainActor in
                bridge.agentCancelMaven()
            }
        }

        var input = IDEMavenSummary.Input(
            commandLine: commandLine,
            projectRoot: root,
            exitCode: nil,
            stdout: "",
            stderr: "",
            duration: Date().timeIntervalSince(started)
        )
        var exitCode: Int?
        var timedOut = false
        var cancelled = false
        switch outcome {
        case .notStarted(let reason), .failed(let reason):
            throw IDEMCPWorkspaceError.buildUnavailable(reason)
        case .finished(let result):
            exitCode = Int(result.exitCode)
            input.exitCode = result.exitCode
            input.stdout = result.stdout
            input.stderr = result.stderr
        case .timedOut(let partial):
            timedOut = true
            input.timedOut = true
            input.stdout = partial.stdout
            input.stderr = partial.stderr
        case .cancelled(let partial):
            cancelled = true
            input.cancelled = true
            input.stdout = partial?.stdout ?? ""
            input.stderr = partial?.stderr ?? ""
        }

        let directories = IDEMavenSummary.freshTestReportDirectories(under: root, since: started)
        if !directories.isEmpty {
            input.tests = JUnitXMLReportParser.parseReports(in: directories, projectRoot: root)
        }

        return IDEMCPBuildResult(
            workspaceID: workspace.windowID.uuidString,
            system: "Maven",
            commandLine: commandLine,
            succeeded: exitCode == 0 && !timedOut && !cancelled,
            exitCode: exitCode,
            timedOut: timedOut,
            cancelled: cancelled,
            summary: IDEMavenSummary.make(input)
        )
    }
}
