import Foundation
import EditorIntelligence

/// Compiler-backed diagnostics for Java: runs `javac` over the editor's text with the project's
/// synced classpath and turns its messages into ``Diagnostic``s.
///
/// The engine only *pulls* diagnostics, but a compile takes far longer than a keystroke, so
/// ``diagnostics(for:)`` returns what it has -- the last result for that file -- and starts a
/// compile in the background; when one finishes, ``setResultHandler(_:)``'s handler tells the host
/// to refresh. Results are keyed by a hash of the compiled text, so refreshes that see unchanged
/// text neither recompile nor reset the idle timer.
///
/// Nothing runs until the host calls ``configure(_:)``, which is where trust and the user's
/// preference are decided.
public actor JavaCompilerDiagnosticsService: DiagnosticProvider {
    public struct Configuration: Sendable {
        public let kind: JavacProjectKind
        public let jdk: JDKInstallation
        public let projectRoot: URL
        /// Scratch space for buffer copies and compiler output; each compile uses (and removes)
        /// its own subdirectory.
        public let workDirectory: URL

        public init(kind: JavacProjectKind, jdk: JDKInstallation, projectRoot: URL, workDirectory: URL) {
            self.kind = kind
            self.jdk = jdk
            self.projectRoot = projectRoot
            self.workDirectory = workDirectory
        }
    }

    public nonisolated let name = "javac"

    /// The warm-`javac` path: when set and a module resolves for the file, compiles go to the
    /// analysis server (with every open buffer as an overlay) and the cold CLI `javac` stays as
    /// the fallback. The client (and its process) is host-owned, typically shared per JDK home
    /// through `JavaAnalysisServerHub`; the service never shuts it down.
    public struct ServerBackend: Sendable {
        public let client: JavaAnalysisServerClient

        public init(client: JavaAnalysisServerClient) {
            self.client = client
        }
    }

    private let launcher: GradleProcessLaunching
    /// How long a file rests before a recheck. The host sets it from the Autoreparse Delay
    /// (a cold `javac` costs seconds, so transient states don't start one); the content
    /// debounce above it already paces refreshes. A warm-server backend, when one lands,
    /// will split this per backend with a zero server wait.
    private var idleDelay: Duration
    private let timeout: Duration
    private let maxConcurrentCompiles: Int

    private var configuration: Configuration?
    private var serverBackend: ServerBackend?
    private var openBufferProvider: (@Sendable () async -> [URL: String])?
    /// Module ids the server already holds this configuration for: `configure` on the server
    /// recreates its cached file manager, so it is only re-sent when the module changes. The
    /// client itself replays these after a server restart.
    private var serverConfiguredModules: [String: JavaAnalysisServerModule] = [:]
    /// Bumped by ``configure(_:)`` and ``reset()`` so a compile that outlives its project never
    /// stores or delivers anything.
    private var generation = 0
    /// Moves when anything a compile depends on other than the file's own text changes (the build
    /// model, dependency jars, generated sources). Results from an older epoch are stale.
    private var dependencyEpoch = 0
    private var cache: [URL: CachedResult] = [:]
    private var pending: [URL: PendingCompile] = [:]
    private var resultHandler: (@Sendable (URL, [Diagnostic]) -> Void)?
    private var reportHandler: (@Sendable (URL, JavaCompileReport) -> Void)?

    private var activeCompiles = 0
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []

    /// One compile's outcome for a file: the mapped diagnostics and whether `javac` got far enough
    /// to attribute the file (so silence means clean).
    public struct JavaCompileReport: Sendable, Equatable {
        public let diagnostics: [Diagnostic]
        public let analyzed: Bool

        public init(diagnostics: [Diagnostic], analyzed: Bool) {
            self.diagnostics = diagnostics
            self.analyzed = analyzed
        }
    }

    /// What the cached compile says about a document, and whether it is for this exact text and
    /// dependency state.
    public struct JavaCompileSnapshot: Sendable, Equatable {
        public let diagnostics: [Diagnostic]
        public let isFresh: Bool
        public let analyzed: Bool
        public let covers: Bool

        public init(diagnostics: [Diagnostic], isFresh: Bool, analyzed: Bool, covers: Bool) {
            self.diagnostics = diagnostics
            self.isFresh = isFresh
            self.analyzed = analyzed
            self.covers = covers
        }
    }

    private struct CachedResult {
        let textHash: Int
        let epoch: Int
        let diagnostics: [Diagnostic]
        let analyzed: Bool
    }

    private struct PendingCompile {
        let textHash: Int
        let epoch: Int
        let task: Task<Void, Never>
    }

    public init(
        launcher: GradleProcessLaunching = SystemGradleProcessLauncher(),
        idleDelay: Duration = .milliseconds(250),
        timeout: Duration = .seconds(30),
        maxConcurrentCompiles: Int = 2
    ) {
        self.launcher = launcher
        self.idleDelay = idleDelay
        self.timeout = timeout
        self.maxConcurrentCompiles = max(1, maxConcurrentCompiles)
    }

    /// How long a file rests before a recheck. The init default covers other hosts; Umbra
    /// sets it from the Autoreparse Delay next to the inspection delay.
    public func setIdleDelay(_ delay: Duration) { idleDelay = delay }

    // MARK: - Configuration

    /// Points the service at a project, or turns it off with `nil`. Drops every cached result and
    /// cancels every compile in flight.
    public func configure(_ configuration: Configuration?) {
        reset()
        self.configuration = configuration
    }

    /// Forgets everything and stops compiling until ``configure(_:)`` is called again.
    public func reset() {
        generation += 1
        for compile in pending.values { compile.task.cancel() }
        pending = [:]
        cache = [:]
        configuration = nil
        serverConfiguredModules = [:]
    }

    /// Points compiles at the warm analysis server when one is available; `nil` (the default)
    /// always uses the cold CLI `javac`. The server stays the preferred path and the CLI the
    /// fallback: a failed server compile transparently recompiles through the CLI.
    public func setServerBackend(_ backend: ServerBackend?) {
        serverBackend = backend
        serverConfiguredModules = [:]
    }

    /// Where the server backend reads the other open buffers from, so a check sees every
    /// unsaved buffer instead of only the checked file. Async because hosts usually snapshot
    /// open documents on the main actor; it is called once per server compile. The checked file
    /// itself is passed as the check text and never duplicated into the overlays.
    public func setOpenBufferProvider(_ provider: (@Sendable () async -> [URL: String])?) {
        openBufferProvider = provider
    }

    public var isEnabled: Bool { configuration != nil }

    /// Called (off the main actor) with each finished compile's diagnostics for one file, an empty
    /// array meaning the file is clean.
    public func setResultHandler(_ handler: (@Sendable (URL, [Diagnostic]) -> Void)?) {
        resultHandler = handler
    }

    /// Like ``setResultHandler(_:)`` with whether the compile attributed the file.
    public func setReportHandler(_ handler: (@Sendable (URL, JavaCompileReport) -> Void)?) {
        reportHandler = handler
    }

    /// Records that something other than the file's text changed (a build, a model, generated
    /// sources). Cached results become stale and the next request compiles again.
    public func noteDependenciesChanged() {
        dependencyEpoch += 1
    }

    // MARK: - DiagnosticProvider

    public func diagnostics(for document: Document) async -> [Diagnostic] {
        await snapshot(for: document).diagnostics
    }

    /// The cached result for `document` (if any) and whether it is current for this text and
    /// dependency epoch. Schedules a compile when it is not current, exactly like
    /// ``diagnostics(for:)``.
    public func snapshot(for document: Document) async -> JavaCompileSnapshot {
        guard let url = compilableURL(for: document) else {
            return JavaCompileSnapshot(diagnostics: [], isFresh: false, analyzed: false, covers: false)
        }
        let hash = document.text.hashValue
        let epoch = dependencyEpoch
        if let cached = cache[url], cached.textHash == hash, cached.epoch == epoch {
            return JavaCompileSnapshot(
                diagnostics: cached.diagnostics, isFresh: true, analyzed: cached.analyzed, covers: true
            )
        }
        // A warm-server compile costs tens of milliseconds, and the host's content debounce (the Autoreparse Delay) has
        // already paced this refresh, so waiting again would only stack the two delays. The cold CLI keeps its idle wait.
        let usesServer = configuration.map { serverBackend != nil
            && JavacInvocationBuilder.serverModule(file: url, text: document.text, kind: $0.kind, jdk: $0.jdk) != nil } ?? false
        schedule(url: url, text: document.text, textHash: hash, epoch: epoch, delay: usesServer ? .zero : idleDelay, force: false)
        guard let cached = cache[url] else {
            return JavaCompileSnapshot(diagnostics: [], isFresh: false, analyzed: false, covers: true)
        }
        return JavaCompileSnapshot(
            diagnostics: cached.diagnostics,
            isFresh: cached.textHash == hash && cached.epoch == epoch,
            analyzed: cached.analyzed,
            covers: true
        )
    }

    public func diagnosticsWithFreshness(for document: Document) async -> (diagnostics: [Diagnostic], staleSources: Set<String>) {
        let diagnostics = await diagnostics(for: document)
        return (diagnostics, isFresh(document) ? [] : ["javac"])
    }

    /// Compiles now, skipping the idle wait -- for a save, or right after a sync -- unless the
    /// result for this exact text is already cached. `force` recompiles regardless: a file that
    /// didn't change can still break when a file it depends on does.
    public func compileNow(_ document: Document, force: Bool = false) {
        guard let url = compilableURL(for: document) else { return }
        let hash = document.text.hashValue
        if !force, let cached = cache[url], cached.textHash == hash, cached.epoch == dependencyEpoch { return }
        schedule(url: url, text: document.text, textHash: hash, epoch: dependencyEpoch, delay: .zero, force: force)
    }

    /// Whether the cached result is for exactly this text and dependency state. Only a fresh
    /// `javac` result may suppress inspection findings in the merger: a stale error must never
    /// hide a current one.
    public func isFresh(_ document: Document) -> Bool {
        guard let url = compilableURL(for: document) else { return false }
        guard let cached = cache[url] else { return false }
        return cached.textHash == document.text.hashValue && cached.epoch == dependencyEpoch
    }

    /// Whether a fresh attributed compile for this document owns compile errors right now.
    public func ownsCompileErrors(for document: Document) -> Bool {
        guard let snapshot = cachedSnapshot(for: document) else { return false }
        return snapshot.isFresh && snapshot.analyzed
    }

    private func cachedSnapshot(for document: Document) -> JavaCompileSnapshot? {
        guard let url = compilableURL(for: document) else { return nil }
        guard let cached = cache[url] else {
            return JavaCompileSnapshot(diagnostics: [], isFresh: false, analyzed: false, covers: true)
        }
        return JavaCompileSnapshot(
            diagnostics: cached.diagnostics,
            isFresh: cached.textHash == document.text.hashValue && cached.epoch == dependencyEpoch,
            analyzed: cached.analyzed,
            covers: true
        )
    }

    /// The compiler's result for exactly this text, awaited: the cached one when the text is
    /// unchanged, else a compile that starts now (superseding any queued one) and finishes before
    /// this returns. `nil` when nothing could be checked -- not a Java file, no configured project
    /// or JDK, `javac` failed to run -- which is different from "no problems". Unlike
    /// ``diagnostics(for:)`` it never answers with the previous text's result.
    public func freshDiagnostics(for document: Document) async -> [Diagnostic]? {
        await freshReport(for: document)?.diagnostics
    }

    /// Like ``freshDiagnostics(for:)`` with whether `javac` attributed the file.
    public func freshReport(for document: Document) async -> JavaCompileReport? {
        guard let url = compilableURL(for: document) else { return nil }
        let hash = document.text.hashValue
        let epoch = dependencyEpoch
        if let cached = cache[url], cached.textHash == hash, cached.epoch == epoch {
            return JavaCompileReport(diagnostics: cached.diagnostics, analyzed: cached.analyzed)
        }
        if let existing = pending[url] {
            existing.task.cancel()
            pending[url] = nil
        }
        guard let result = await compile(
            url: url, text: document.text, textHash: hash, epoch: epoch, generation: generation
        ) else { return nil }
        return JavaCompileReport(diagnostics: result.diagnostics, analyzed: result.analyzed)
    }

    /// Whether a compile will run for this file: configured, Java, addressable, not elided.
    /// Without this, `isFresh` can't tell "stale result" from "never compiles", and callers
    /// would mark `javac` stale forever on files the compiler will never touch.
    public func covers(_ document: Document) -> Bool { compilableURL(for: document) != nil }

    private func compilableURL(for document: Document) -> URL? {
        guard configuration != nil,
              document.languageIdentifier == "java",
              let url = document.url,
              !document.isDependencySource,
              !document.contentSnapshot.isElided else { return nil }
        return url.standardizedFileURL
    }

    // MARK: - Scheduling

    private func schedule(url: URL, text: String, textHash: Int, epoch: Int, delay: Duration, force: Bool) {
        if let existing = pending[url] {
            // Same text and dependency state already waiting (or compiling): leave it alone, so
            // a refresh that changed nothing neither restarts the compile nor pushes the idle
            // deadline back. New text, a new epoch, or a forced request supersedes it; cancelling
            // kills the running `javac`.
            if !force, existing.textHash == textHash, existing.epoch == epoch { return }
            existing.task.cancel()
        }
        let currentGeneration = generation
        let task = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            await self.compile(url: url, text: text, textHash: textHash, epoch: epoch, generation: currentGeneration)
        }
        pending[url] = PendingCompile(textHash: textHash, epoch: epoch, task: task)
    }

    private struct CompileResult {
        let diagnostics: [Diagnostic]
        let analyzed: Bool
    }

    @discardableResult
    private func compile(
        url: URL, text: String, textHash: Int, epoch: Int, generation compileGeneration: Int
    ) async -> CompileResult? {
        await acquireSlot()
        defer { releaseSlot() }
        guard !Task.isCancelled, compileGeneration == generation, let configuration else { return nil }

        let workDirectory = configuration.workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }

        var result: CompileResult?
        if let backend = serverBackend,
           let module = JavacInvocationBuilder.serverModule(
               file: url, text: text, kind: configuration.kind, jdk: configuration.jdk, projectRoot: configuration.projectRoot
           ) {
            result = await runOnServer(backend, module: module, url: url, text: text)
            if result == nil, !Task.isCancelled {
                // The server failed this compile (or never ran): the cold CLI stays the fallback.
                result = await runCLI(url: url, text: text, in: configuration, workDirectory: workDirectory)
            }
        } else {
            result = await runCLI(url: url, text: text, in: configuration, workDirectory: workDirectory)
        }

        guard !Task.isCancelled, compileGeneration == generation, epoch == dependencyEpoch else { return nil }
        // Done with this text, whatever came out: a failed run must not block a retry.
        if pending[url]?.textHash == textHash, pending[url]?.epoch == epoch { pending[url] = nil }
        guard let result else { return nil }
        cache[url] = CachedResult(textHash: textHash, epoch: epoch, diagnostics: result.diagnostics, analyzed: result.analyzed)
        resultHandler?(url, result.diagnostics)
        reportHandler?(url, JavaCompileReport(diagnostics: result.diagnostics, analyzed: result.analyzed))
        return result
    }

    /// The cold CLI path. A file that can't be checked meaningfully (outside every source set,
    /// JDK without `javac`) answers `[]`; a failed run answers `nil`.
    private func runCLI(
        url: URL, text: String, in configuration: Configuration, workDirectory: URL
    ) async -> CompileResult? {
        guard let invocation = JavacInvocationBuilder.build(
            file: url, text: text, kind: configuration.kind, jdk: configuration.jdk, workDirectory: workDirectory
        ) else {
            // Nothing meaningful to check (file outside every source set, JDK without javac).
            return CompileResult(diagnostics: [], analyzed: false)
        }
        return await run(invocation, text: text, in: configuration)
    }

    /// The warm path: one `check` with every other open buffer as an overlay. `nil` when the
    /// server failed (the caller falls back to the CLI) or the wait was superseded; `[]` is a
    /// genuinely clean file. Only diagnostics about the checked file are kept: the rest belong
    /// to the files they are about and are reported when those files compile.
    private func runOnServer(
        _ backend: ServerBackend, module: JavaAnalysisServerModule, url: URL, text: String
    ) async -> CompileResult? {
        do {
            if serverConfiguredModules[module.moduleId] != module {
                try await backend.client.configure(module)
                serverConfiguredModules[module.moduleId] = module
            }
            let checked = url.standardizedFileURL
            let overlays = (await openBufferProvider?() ?? [:])
                .filter { $0.key.standardizedFileURL != checked }
                .map { JavaAnalysisServerOverlay(file: $0.key.standardizedFileURL, text: $0.value) }
            let report = try await backend.client.checkReport(
                moduleId: module.moduleId, file: checked, text: text, overlays: overlays
            )
            let lines = LineTable(text)
            let diagnostics: [Diagnostic] = report.diagnostics.compactMap { diagnostic in
                if let file = diagnostic.file, !Self.isSameFile(file, checked) { return nil }
                if let mapped = diagnostic.diagnostic(in: text) { return mapped }
                // A position-less error about this file pins to its top, like the CLI path.
                guard diagnostic.severity == .error else { return nil }
                let (start, end) = lines.range(line: 0, column: nil)
                return Diagnostic(
                    severity: .error, message: diagnostic.message,
                    range: TextRange(start: lines.position(atOffset: start), end: lines.position(atOffset: end)),
                    source: "javac", code: diagnostic.diagnosticCode
                )
            }
            return CompileResult(diagnostics: diagnostics, analyzed: report.analyzed)
        } catch {
            return nil
        }
    }

    /// `nil` when the run produced nothing usable (couldn't launch, timed out, killed): the last
    /// good result then stays in place rather than being replaced by a false "clean".
    private func run(_ invocation: JavacInvocation, text: String, in configuration: Configuration) async -> CompileResult? {
        do {
            try FileManager.default.createDirectory(at: invocation.bufferFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: invocation.bufferFile, atomically: false, encoding: .utf8)
            let output = try await launcher.launch(
                GradleCommand(
                    executable: invocation.executable,
                    arguments: invocation.arguments,
                    currentDirectory: configuration.projectRoot,
                    environment: invocation.environment
                ),
                timeout: timeout,
                output: nil
            )
            let messages = JavacOutputParser.parse(output.stderr)
            // `javac` exits 0 (clean) or 1 (errors); anything else with no messages is a failed
            // invocation, not a clean file.
            if messages.isEmpty, output.exitCode != 0, output.exitCode != 1 { return nil }
            let diagnostics = Self.diagnostics(from: messages, compiledFile: invocation.bufferFile, text: text)
            // A parser error about this file means javac stopped before attributing it; silence
            // from such a run must not read as clean.
            let parsed = !messages.contains { message in
                guard message.severity == .error else { return false }
                if let file = message.file, !Self.isSameFile(file, invocation.bufferFile) { return false }
                return JavaParserErrorOverlap.isParserError(Self.splitCategory(message.message).0)
            }
            return CompileResult(diagnostics: diagnostics, analyzed: parsed)
        } catch {
            return nil
        }
    }

    // MARK: - Concurrency limit

    private func acquireSlot() async {
        if activeCompiles < maxConcurrentCompiles {
            activeCompiles += 1
            return
        }
        await withCheckedContinuation { slotWaiters.append($0) }
    }

    private func releaseSlot() {
        if slotWaiters.isEmpty {
            activeCompiles -= 1
        } else {
            slotWaiters.removeFirst().resume()
        }
    }

    // MARK: - Mapping

    /// Maps `javac` messages about `compiledFile` (and file-less errors) onto positions in `text`.
    /// Messages about other files are dropped: they are reported when those files are compiled.
    static func diagnostics(from messages: [JavacMessage], compiledFile: URL, text: String) -> [Diagnostic] {
        let lines = LineTable(text)
        var result: [Diagnostic] = []
        for message in messages {
            let lineIndex: Int
            if let file = message.file {
                guard Self.isSameFile(file, compiledFile) else { continue }
                lineIndex = message.line - 1
            } else {
                // A message with no file is about the compilation as a whole; only errors matter,
                // and they are pinned to the top of the file.
                guard message.severity == .error else { continue }
                lineIndex = 0
            }
            result.append(Self.diagnostic(from: message, lineIndex: lineIndex, lines: lines, source: "javac"))
        }
        return result
    }

    static func diagnostic(from message: JavacMessage, lineIndex: Int, lines: LineTable, source: String) -> Diagnostic {
        let (start, end) = lines.range(line: lineIndex, column: message.column)
        let (text, code) = splitCategory(message.message)
        return Diagnostic(
            severity: message.severity == .error ? .error : .warning,
            message: text,
            range: TextRange(start: lines.position(atOffset: start), end: lines.position(atOffset: end)),
            source: source,
            code: code
        )
    }

    /// `javac` prints a path as it was given, while the URL may have collapsed a doubled slash or
    /// sit behind a symlink (`/var` -> `/private/var`), so compare resolved paths.
    private static func isSameFile(_ printed: String, _ compiledFile: URL) -> Bool {
        if printed == compiledFile.path { return true }
        return URL(fileURLWithPath: printed).resolvingSymlinksInPath().path
            == compiledFile.resolvingSymlinksInPath().path
    }

    /// `[deprecation] foo() is deprecated` -> ("foo() is deprecated", "deprecation").
    static func splitCategory(_ message: String) -> (String, String?) {
        guard message.hasPrefix("["), let close = message.firstIndex(of: "]") else { return (message, nil) }
        let code = String(message[message.index(after: message.startIndex)..<close])
        let rest = message[message.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty, !rest.isEmpty, !code.contains(" ") else { return (message, nil) }
        return (rest, code)
    }
}

/// Line starts of a text, in UTF-16 offsets. Lines end at `\n`, `\r\n` or `\r`, as `javac` counts
/// them.
struct LineTable {
    private let utf16: [UInt16]
    private let lineStarts: [Int]

    init(_ text: String) {
        let units = Array(text.utf16)
        var starts = [0]
        var index = 0
        while index < units.count {
            let unit = units[index]
            index += 1
            if unit == 0x0A {
                starts.append(index)
            } else if unit == 0x0D {
                if index < units.count, units[index] == 0x0A { index += 1 }
                starts.append(index)
            }
        }
        self.utf16 = units
        self.lineStarts = starts
    }

    private func lineEnd(_ line: Int) -> Int {
        var end = lineStarts[line]
        while end < utf16.count, utf16[end] != 0x0A, utf16[end] != 0x0D { end += 1 }
        return end
    }

    /// The range to underline. With a column: the identifier starting there, else one character
    /// (stepping back onto the previous character when the column is at the line's end, as for
    /// "';' expected"). Without one: the line, minus its indentation.
    func range(line requestedLine: Int, column: Int?) -> (start: Int, end: Int) {
        let line = min(max(0, requestedLine), lineStarts.count - 1)
        let lineStart = lineStarts[line]
        let lineEnd = lineEnd(line)

        guard let column else {
            var start = lineStart
            while start < lineEnd, utf16[start] == 0x20 || utf16[start] == 0x09 { start += 1 }
            return (start, lineEnd)
        }

        var start = min(lineStart + column, lineEnd)
        var end = start
        while end < lineEnd, Self.isIdentifierUnit(utf16[end]) { end += 1 }
        if end == start, end < lineEnd { end += 1 }
        if end == start, start > lineStart { start -= 1 }
        return (start, end)
    }

    func position(atOffset offset: Int) -> TextPosition {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return TextPosition(line: low, column: offset - lineStarts[low], utf16Offset: offset)
    }

    private static func isIdentifierUnit(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x24: return true
        default: return unit > 0x7F
        }
    }
}

/// Maps every file-bound `javac` message of a whole build (Gradle's `compileJava` output) onto
/// diagnostics, grouped by the file they are about. Unlike the per-file mapping above, nothing is
/// dropped for being about another file.
public enum JavacDiagnosticsMapper {
    /// - Parameters:
    ///   - baseDirectory: resolves a relative path in the output (Gradle prints absolute ones).
    ///   - textFor: the text of a file, so columns land on real characters (an open buffer, else
    ///     the file on disk). A file it returns `nil` for keeps its line and column as printed.
    ///
    /// Messages with no file are dropped: they describe the build, not a place in a source file.
    public static func diagnostics(
        from messages: [JavacMessage],
        source: String,
        baseDirectory: URL? = nil,
        textFor: (URL) -> String?
    ) -> [URL: [Diagnostic]] {
        var tables: [URL: LineTable?] = [:]
        var result: [URL: [Diagnostic]] = [:]
        for message in messages {
            guard let printed = message.file else { continue }
            let url = fileURL(for: printed, baseDirectory: baseDirectory)
            if tables[url] == nil {
                tables[url] = .some(textFor(url).map(LineTable.init))
            }
            let lineIndex = max(0, message.line - 1)
            if let lines = tables[url] ?? nil {
                result[url, default: []].append(
                    JavaCompilerDiagnosticsService.diagnostic(from: message, lineIndex: lineIndex, lines: lines, source: source)
                )
            } else {
                let (text, code) = JavaCompilerDiagnosticsService.splitCategory(message.message)
                let start = TextPosition(line: lineIndex, column: message.column ?? 0, utf16Offset: message.column ?? 0)
                let end = TextPosition(line: lineIndex, column: (message.column ?? 0) + 1, utf16Offset: (message.column ?? 0) + 1)
                result[url, default: []].append(Diagnostic(
                    severity: message.severity == .error ? .error : .warning,
                    message: text,
                    range: TextRange(start: start, end: end),
                    source: source,
                    code: code
                ))
            }
        }
        return result
    }

    private static func fileURL(for printed: String, baseDirectory: URL?) -> URL {
        if printed.hasPrefix("/") || baseDirectory == nil {
            return URL(fileURLWithPath: printed).standardizedFileURL
        }
        return URL(fileURLWithPath: printed, relativeTo: baseDirectory).standardizedFileURL
    }
}
