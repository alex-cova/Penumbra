import AgentKit
import AppKit
import EditorIntelligence
import Foundation
import GitIntelligence

/// What the agent calls on its window: editor context, writes through the live buffers, problems,
/// builds, local history and the consent prompts. It is the `IDEAgentHost` of `workspace.agent`, a
/// separate object so `IDEWorkspace` does not conform; it holds the window it adapts weakly, since
/// the window owns the agent that owns it. A run that is winding down can keep this object alive
/// after the window is gone, so every call answers with nothing, or refuses, once it is.
@MainActor
final class IDEAgentBridge: IDEAgentHost {
    weak var workspace: IDEWorkspace?

    var backgroundRoot: URL?
    private lazy var backgroundGit = IDEGitTrustRunner(base: IDEGitSupport.runner, trust: IDESharedServices.shared.gitTrust)

    init(workspace: IDEWorkspace? = nil) {
        self.workspace = workspace
    }

    var agentBrowserTab: IDEAIModeController? { workspace?.aiMode }

    func agentUnsavedBuffers() -> [String: String] { workspace?.unsavedBuffers() ?? [:] }

    /// The open project, else (in AI mode only) a scratch folder, so Code can answer without one. The
    /// docked panel and the editor's agent entry points still need a real project.
    var agentProjectRoot: URL? {
        if let backgroundRoot { return backgroundRoot }
        guard let workspace else {
            return nil
        }
        return workspace.project.rootURL ?? (workspace.mode.current == .ai ? Self.agentScratchFolder : nil)
    }

    /// Where Code works when no folder is open: a plain folder in Application Support the agent may use.
    static let agentScratchFolder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let support = IDESharedServices.testStoreDirectory ?? base.appendingPathComponent("com.umbra.editor", isDirectory: true)
        let url = support.appendingPathComponent("Scratch", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func agentShowLocalHistory() {
        workspace?.showLocalHistory()
    }

    /// The first time `.umbra/settings.local.json` is created. Tests turn session persistence off and
    /// must not stop on a modal; they keep the notice that tells the user to add the line.
    func agentOfferGitignore(_ relativePath: String) -> Bool {
        guard IDEWorkspace.isSessionPersistenceEnabled, let workspace, let root = workspace.project.rootURL else {
            return false
        }
        var alert = IDEAlert.confirm(
            "Add to .gitignore",
            detail: "\(relativePath) holds rules for you alone. Add it to .gitignore so it stays out of a shared project.",
            confirm: "Add to .gitignore", cancel: "Not Now")
        guard workspace.alertPresenter.confirms(&alert) else {
            return false
        }
        let url = root.appendingPathComponent(".gitignore")
        let existing = try? String(contentsOf: url, encoding: .utf8)
        guard let updated = IDEAgentPermissionFiles.gitignore(adding: relativePath, to: existing) else {
            return true
        }
        do {
            try updated.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    func agentEditorContext() -> String {
        guard let workspace else {
            return ""
        }
        var lines = ["[Editor state, for orientation only]"]
        if let url = workspace.workbench.activePane.selectedDocument?.url {
            lines.append("Active file: \(workspace.agentEntry.relativePath(url))")
        }
        var seen = Set<String>()
        let open = workspace.workbench.allDocuments()
            .compactMap(\.url)
            .map(workspace.agentEntry.relativePath)
            .filter { seen.insert($0).inserted }
        if !open.isEmpty {
            lines.append("Open files: " + open.prefix(15).joined(separator: ", ") + (open.count > 15 ? ", …" : ""))
        }
        lines.append("Problems: \(workspace.problems.errorCount) errors, \(workspace.problems.warningCount) warnings")
        lines.append("[End editor state]")
        return lines.joined(separator: "\n")
    }

    func agentSelection() -> IDEAgentSelection? {
        guard let workspace, let url = workspace.workbench.activePane.selectedDocument?.url else {
            return nil
        }
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        let range = textView.selectedRange
        guard range.length > 0, let selected = textView.text(in: range), !selected.isEmpty else {
            return nil
        }
        let start = (textView.textLocation(at: range.location)?.lineNumber ?? 0) + 1
        // A selection that ends right after a newline doesn't include the next line.
        let trimmed = selected.hasSuffix("\n") ? String(selected.dropLast()) : selected
        let end = start + trimmed.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        return IDEAgentSelection(path: workspace.agentEntry.relativePath(url), startLine: start, endLine: end, text: selected)
    }

    func agentOpenText(title: String, text: String) {
        guard let workspace else {
            return
        }
        // What the agent hands over is shown in the editor, so AI mode steps aside.
        workspace.mode.showEditorBesideChat()
        workspace.openUntitled(displayName: title, text: text)
    }

    func agentRecordWrite(path: String, before: String?, after: String?, source: IDELocalHistorySource, group: UUID?) {
        workspace?.localHistory.record(path: path, text: after, source: source, group: group, before: before)
    }

    func agentInsertAtCaret(_ text: String) -> Bool {
        guard let workspace else {
            return false
        }
        workspace.mode.showEditorBesideChat()
        guard let document = workspace.workbench.activePane.selectedDocument, document.contentKind == .text else {
            return false
        }
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        textView.replace(textView.selectedRange, withText: text)
        workspace.focusActiveEditor()
        return true
    }

    func agentOpenFilePaths() -> [String] {
        guard let workspace else {
            return []
        }
        var seen = Set<String>()
        return workspace.workbench.allDocuments()
            .filter { $0.contentKind == .text }
            .compactMap(\.url)
            .map(workspace.agentEntry.relativePath)
            .filter { seen.insert($0).inserted }
    }

    func agentTerminalTail(lines: Int) -> String? {
        workspace?.terminal.activeTerminalHost()?.recentText(lines: lines)
    }

    func agentFileSuggestions(query: String, limit: Int) -> [String] {
        guard let workspace else {
            return []
        }
        let index = workspace.paletteFileIndex
        let open = workspace.workbench.allDocuments().compactMap(\.url)
        return index.search(query, limit: limit, boosts: open).hits.map { index.entry(at: $0.index).relativePath }
    }

    func agentProblems() -> [IDEAgentProblem] {
        guard let workspace else {
            return []
        }
        return workspace.problems.files.flatMap { file in
            file.rows.map { row in
                IDEAgentProblem(
                    path: workspace.agentEntry.relativePath(file.url),
                    // Diagnostics count lines from 0; the model reads files with 1-based numbers.
                    line: row.diagnostic.range.start.line + 1,
                    severity: String(describing: row.diagnostic.severity),
                    source: row.diagnostic.source,
                    message: row.diagnostic.message)
            }
        }
    }

    // MARK: - Writes

    private func agentURL(_ relativePath: String) throws -> URL {
        guard let root = workspace?.project.rootURL else { throw AgentWorkspaceError.readOnly }
        return root.appendingPathComponent(relativePath).standardizedFileURL
    }

    func agentReplaceText(relativePath: String, expecting: String, edits: [AgentTextEdit]) async throws {
        if let backgroundRoot {
            return try await DiskAgentWorkspace(root: backgroundRoot).replaceText(path: relativePath, expecting: expecting, edits: edits)
        }
        guard let workspace else {
            throw AgentWorkspaceError.readOnly
        }
        let url = try agentURL(relativePath)
        if workspace.workbench.allDocuments().contains(where: {
            $0.url?.standardizedFileURL.path == url.path && $0.contentKind != .text
        }) {
            throw AgentWorkspaceError.notText(relativePath)
        }
        // What the model based its edit on must still be what is in the editor (or on disk).
        let current = workspace.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
        guard current == expecting else { throw AgentWorkspaceError.changedSinceRead(relativePath) }

        let textEdits = try IDEAgentEditTranslator.textEdits(edits, in: expecting)
        workspace.problems.noteAgentEdit(of: url)
        let result = await IDEWorkspaceEditApplier(host: workspace).apply(WorkspaceEdit(changes: [url: textEdits]))
        if let failure = result.failures[url] { throw AgentWorkspaceError.writeFailed(path: relativePath, reason: failure) }
    }

    func agentCreateFile(relativePath: String, contents: String) async throws {
        if let backgroundRoot {
            return try await DiskAgentWorkspace(root: backgroundRoot).createFile(path: relativePath, contents: contents)
        }
        guard let workspace else {
            throw AgentWorkspaceError.readOnly
        }
        let url = try agentURL(relativePath)
        workspace.problems.noteAgentEdit(of: url)
        let result = await IDEWorkspaceEditApplier(host: workspace).apply(WorkspaceEdit(fileCreations: [(url, contents)]))
        if let failure = result.failures[url] { throw AgentWorkspaceError.writeFailed(path: relativePath, reason: failure) }
    }

    func agentTrashFile(relativePath: String) async throws {
        if let backgroundRoot {
            return try await DiskAgentWorkspace(root: backgroundRoot).trashFile(path: relativePath)
        }
        guard let workspace else {
            throw AgentWorkspaceError.readOnly
        }
        let url = try agentURL(relativePath)
        let result = await IDEWorkspaceEditApplier(host: workspace).apply(WorkspaceEdit(fileDeletions: [url]))
        if let failure = result.failures[url] { throw AgentWorkspaceError.writeFailed(path: relativePath, reason: failure) }
    }

    func agentShowDiff(relativePath: String, original: String?) {
        guard let root = agentProjectRoot else {
            return
        }
        agentShowDiff(relativePath: relativePath, original: original, root: root)
    }

    func agentShowDiff(relativePath: String, original: String?, root: URL) {
        guard let workspace, let url = try? PathJail(root: root).resolve(relativePath) else {
            return
        }
        workspace.mode.showEditorBesideChat()
        let name = url.lastPathComponent
        workspace.diffs.openDiff(IDEDiffRequest(
            left: IDEDiffSide(source: .text(original ?? ""), title: original == nil ? "Before (new file)" : "Before the agent"),
            right: IDEDiffSide(source: .workingTree(path: url.path), title: "Now"),
            filePath: url.path,
            title: "\(name) (agent)"))
    }

    // MARK: - Commands and builds

    var agentIsGradleProject: Bool { workspace?.gradle.isActive ?? false }
    var agentIsMavenProject: Bool {
        guard let workspace else {
            return false
        }
        return workspace.maven.isActive && !workspace.gradle.isActive
    }

    func agentProjectTaskNames() -> [String] {
        guard let system = workspace?.projectSystems.active, !["gradle", "maven"].contains(system.id) else {
            return []
        }
        return system.tasks.map(\.path)
    }

    func agentRunProjectTask(_ name: String) async -> String {
        guard let system = workspace?.projectSystems.active, !["gradle", "maven"].contains(system.id) else {
            return "This folder has no project tasks. Use the gradle or maven tool for those builds."
        }
        guard system.tasks.contains(where: { $0.path == name }) else {
            let known = system.tasks.map(\.path).joined(separator: ", ")
            return known.isEmpty ? "\(system.displayName) has no tasks." : "Unknown task. Known tasks: \(known)"
        }
        system.runTasks([name])
        return "Started \(system.displayName) task \(name)."
    }

    /// Java tools are offered in a Gradle project or when a Java file is open: elsewhere they would
    /// only add to the tool list a small model has to read.
    func agentJavaNavigator() -> (any IDEAgentNavigating)? {
        guard let workspace, hasAgentNavigableSource else {
            return nil
        }
        return IDEEngineAgentNavigator(engine: workspace.navigationEngine)
    }

    func agentHoverEngine() -> HoverEngine? {
        guard let workspace, hasAgentNavigableSource else {
            return nil
        }
        return workspace.hoverEngine
    }

    func agentRenameProvider() -> (any RenameProviding)? {
        guard let workspace, hasAgentNavigableSource else {
            return nil
        }
        return workspace.languages.rename
    }

    private var hasAgentNavigableSource: Bool {
        guard let workspace else {
            return false
        }
        let extensions = ["java", "swift", "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"]
        return workspace.gradle.isActive || workspace.swiftPM.isActive || workspace.xcode.isActive || workspace.npm.isActive
            || workspace.workbench.allDocuments().contains { extensions.contains($0.url?.pathExtension.lowercased() ?? "") }
    }

    /// The closures hold the window weakly: a running session must not keep it alive.
    func agentSymbolSearch() -> (any IDEAgentSymbolSearching)? {
        guard let workspace, hasAgentNavigableSource else {
            return nil
        }
        return IDEIndexAgentSymbolSearch(
            javaIndex: workspace.javaSupport.javaIndex,
            swiftIndex: workspace.swiftSupport.index,
            typeScriptIndex: workspace.typescriptSupport.index,
            text: { [weak self] url in
                if let open = await MainActor.run(body: { self?.workspace?.openBufferText(for: url) }) {
                    return open
                }
                return try? String(contentsOf: url, encoding: .utf8)
            },
            structureProvider: { [weak self] language in
                await MainActor.run { self?.workspace?.languages.structure(for: language) }
            },
            readiness: { [weak self] in await self?.agentIndexReadiness() ?? .ready })
    }

    /// What is building right now: the activity the language supports report, plus walks that began
    /// outside them and a Java model that is about to replace the (still empty) source index.
    private func agentIndexReadiness() async -> IDEAgentIndexReadiness {
        guard let workspace else {
            return .ready
        }
        var pending = workspace.indexActivity.active
        if workspace.javaSupport.isLoadingJavaModel { pending.insert(.javaSources) }
        if await workspace.swiftSupport.index.isBuilding { pending.insert(.swift) }
        if await workspace.typescriptSupport.index.isBuilding { pending.insert(.typeScript) }
        return IDEAgentIndexReadiness(pending: pending)
    }

    func agentLineText(url: URL, line: Int) -> String? {
        guard line >= 1, let workspace,
              let text = workspace.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
        else { return nil }
        var number = 1
        for piece in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if number == line {
                return String(piece)
            }
            number += 1
        }
        return nil
    }

    func agentCommandEnvironment() async -> [String: String] {
        guard let workspace else {
            return AgentCommandEnvironment.make(javaHome: nil, loginPath: await IDELoginShellPath.shared.entries(),
                                                extras: IDEAgentSettings.shared.commandEnvironment)
        }
        let javaHome = await workspace.javaSupport.jdk.resolveForGradle()?.installation.home
        let loginPath = await IDELoginShellPath.shared.entries()
        return AgentCommandEnvironment.make(
            javaHome: javaHome, loginPath: loginPath, extras: IDEAgentSettings.shared.commandEnvironment)
    }

    func agentSaveBuffers(relativePaths: [String]) async {
        guard let workspace else {
            return
        }
        for path in relativePaths {
            guard let url = try? agentURL(path) else { continue }
            _ = await workspace.saveBuffer(at: url)
        }
    }

    func agentRunGradle(tasks: [String], options: [String], timeout: TimeInterval) async -> IDEGradleRunOutcome {
        guard let workspace else {
            return .notStarted("The window is closed.")
        }
        workspace.agent.isGradleRunActive = true
        defer { workspace.agent.isGradleRunActive = false }
        let arguments = options.contains("--no-configuration-cache") ? options : options + ["--no-configuration-cache"]
        return await withCheckedContinuation { continuation in
            workspace.gradle.runGradleTasks(tasks, extraArguments: arguments, timeout: .seconds(timeout)) { outcome in
                continuation.resume(returning: outcome)
            }
        }
    }

    func agentCancelGradle() {
        // Only a run the agent started: the user's own build is not Stop's to end.
        guard let workspace, workspace.agent.isGradleRunActive else {
            return
        }
        workspace.gradle.cancelTasks()
    }

    func agentRunMaven(goals: [String], options: [String], timeout: TimeInterval) async -> IDEMavenRunOutcome {
        guard let workspace else {
            return .notStarted("The window is closed.")
        }
        workspace.agent.isMavenRunActive = true
        defer { workspace.agent.isMavenRunActive = false }
        return await withCheckedContinuation { continuation in
            workspace.maven.runGoals(goals, module: nil, extraArguments: options, timeout: .seconds(timeout)) { outcome in
                continuation.resume(returning: outcome)
            }
        }
    }

    func agentCancelMaven() {
        // Only a run the agent started, as for Gradle.
        guard let workspace, workspace.agent.isMavenRunActive else {
            return
        }
        workspace.maven.cancelTasks()
    }

    func agentRevealMaven() {
        guard let workspace else {
            return
        }
        workspace.sidebar.isProjectSidebarVisible = true
        workspace.showMavenOutput()
    }

    func agentShowFile(relativePath: String, line: Int?, column: Int?) async throws {
        guard let workspace else { throw ToolError("Open the project window to show files in the editor.") }
        await workspace.agentEntry.openCitedFile(IDEAgentFileLinks.Reference(path: relativePath, line: line, column: column))
    }

    func agentRevealGradle() {
        guard let workspace else {
            return
        }
        workspace.sidebar.isProjectSidebarVisible = true
        workspace.showGradleOutput()
    }

    func agentShowCommand(id: UUID, title: String, line: String?) {
        workspace?.showAgentCommand(id: id, title: title, line: line)
    }

    /// One question for all the servers a project's files list, naming each command line or URL,
    /// because what runs is the program with this user's permissions, and what is contacted gets
    /// the project's headers.
    func agentConfirmGitTrust(_ repository: GitRepository) async -> Bool {
        guard let workspace else {
            return false
        }
        return await workspace.gitStatus.confirmTrusted(repository)
    }

    func agentIntegratedFiles(_ paths: Set<String>) {
        workspace?.gitStatus.refresh(invalidating: paths)
    }

    func agentGitRunner() -> any GitRunning { workspace?.gitStatus.gitRunner ?? backgroundGit }

    func agentPresentationAnchor() -> NSWindow? { workspace?.window }

    func agentConfirmMCPServers(_ servers: [MCPServerConfig]) async -> Set<String> {
        guard let workspace, !servers.isEmpty else {
            return []
        }
        let listing = servers.prefix(8).map { server -> String in
            var line = "• \(server.name): \(server.displayCommand)"
            switch server.transport {
            case .stdio(_, _, let env):
                if !env.isEmpty { line += "   (sets \(env.keys.sorted().joined(separator: ", ")))" }
            case .http(_, let headers):
                if !headers.isEmpty { line += "   (sends \(headers.keys.sorted().joined(separator: ", ")))" }
            }
            return line
        }.joined(separator: "\n") + (servers.count > 8 ? "\n… and \(servers.count - 8) more" : "")
        let names = servers.count == 1 ? "an MCP server" : "\(servers.count) MCP servers"
        var alert = IDEAlert.confirm(
            "This project wants to use \(names).",
            detail: "\(listing)\n\nLocal ones are programs from the project's own files. They run on this Mac with your permissions. Remote ones are contacted over the network with the headers shown. The agent can use what they offer (each use asks first). Allow them only if you trust this project.",
            confirm: "Allow", cancel: "Not Now")
        let allowed = await workspace.alertPresenter.confirms(&alert, in: workspace.window)
        return allowed ? Set(servers.map(IDEMCPStore.fingerprint(of:))) : []
    }

    /// One question for all the hooks a project's settings files list, showing each command,
    /// because what runs is a shell command with this user's permissions.
    func agentConfirmToolHooks(_ hooks: [IDEAgentHookEntry]) async -> Bool {
        guard let workspace, !hooks.isEmpty else {
            return false
        }
        let listing = hooks.prefix(8).map { hook in
            "• \(hook.event.rawValue) \(hook.matcher.isEmpty ? "*" : hook.matcher): \(hook.command)"
        }.joined(separator: "\n") + (hooks.count > 8 ? "\n… and \(hooks.count - 8) more" : "")
        let names = hooks.count == 1 ? "a hook" : "\(hooks.count) hooks"
        var alert = IDEAlert.confirm(
            "This project wants to run \(names) for the agent.",
            detail: "\(listing)\n\nThese are shell commands from the project's own settings files. They run on this Mac with your permissions whenever the agent calls a matching tool. Allow them only if you trust this project.",
            confirm: "Allow", cancel: "Not Now")
        return await workspace.alertPresenter.confirms(&alert, in: workspace.window)
    }

    /// One question for the tools a project's skill or command pre-approves, listing each, because for the run it
    /// starts those calls no longer ask.
    func agentConfirmSkillTools(kind: String, name: String, source: String, tools: [String]) async -> Bool {
        guard !tools.isEmpty else {
            return true
        }
        guard let workspace else {
            return false
        }
        let listing = tools.prefix(10).map { "• \($0)" }.joined(separator: "\n") + (tools.count > 10 ? "\n… and \(tools.count - 10) more" : "")
        var alert = IDEAlert.confirm(
            "This project's /\(name) \(kind) wants to pre-approve tools for the agent.",
            detail: "From \(source):\n\(listing)\n\nWhile it runs, matching tool calls (commands included) go ahead without asking. Allow it only if you trust this project. \"Run Without Them\" still runs it, with every tool asking as usual.",
            confirm: "Allow", cancel: "Run Without Them")
        return await workspace.alertPresenter.confirms(&alert, in: workspace.window)
    }

    func agentProblemsAfterEdit(relativePaths: [String], timeout: TimeInterval) async -> String? {
        guard let workspace else {
            return nil
        }
        // Only an open file the editor already analyses has anything to report: a file written to disk,
        // or a language with no analysis, would only make this wait out its timeout.
        let open = relativePaths.compactMap { path -> (path: String, url: URL)? in
            guard let url = try? agentURL(path), workspace.openBufferText(for: url) != nil, workspace.problems.hasEditorReport(for: url) else {
                return nil
            }
            return (path, url)
        }
        guard !open.isEmpty else {
            return nil
        }
        let settled = await IDEAgentEditProblems.wait(timeout: timeout) {
            open.allSatisfy { workspace.problems.hasEditorReportSinceAgentEdit(for: $0.url) }
        }
        let errors = open.flatMap { file in
            workspace.problems.currentErrors(for: file.url).map {
                IDEAgentEditProblems.Row(path: file.path, line: $0.range.start.line + 1, message: $0.message)
            }
        }
        return IDEAgentEditProblems.note(errors: errors, analysed: settled)
    }

    func agentFreshProblems(relativePaths: [String]) async -> IDEAgentFreshProblems {
        guard let workspace else {
            return IDEAgentFreshProblems(unavailable: "The window is closed.")
        }
        let javaFiles = relativePaths.filter { $0.hasSuffix(".java") }
        guard !javaFiles.isEmpty else {
            return IDEAgentFreshProblems()
        }
        guard await workspace.javaSupport.compilerDiagnostics.isEnabled else {
            return IDEAgentFreshProblems(unavailable: "no JDK is configured for this project, or it has not finished syncing")
        }

        var result = IDEAgentFreshProblems()
        for path in javaFiles {
            guard let url = try? agentURL(path),
                  let text = workspace.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
            else { continue }
            let start = TextPosition(line: 0, column: 0, utf16Offset: 0)
            let document = EditorIntelligence.Document(
                url: url, displayName: url.lastPathComponent,
                contentSnapshot: TextSnapshot(version: 0, text: text),
                selection: Selection(range: EditorIntelligence.TextRange(start: start, end: start)),
                cursor: Cursor(position: start),
                viewport: Viewport(x: 0, y: 0, width: 0, height: 0),
                languageIdentifier: "java")
            guard let diagnostics = await workspace.javaSupport.compilerDiagnostics.freshDiagnostics(for: document) else {
                result.unavailable = "javac did not produce a result for \(path)"
                continue
            }
            result.problems += diagnostics.map {
                IDEAgentProblem(
                    path: path, line: $0.range.start.line + 1, severity: String(describing: $0.severity),
                    source: $0.source, message: $0.message)
            }
        }
        return result
    }

}
