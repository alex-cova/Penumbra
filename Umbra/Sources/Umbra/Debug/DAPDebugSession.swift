import Foundation
import Observation
import SubprocessKit

/// One expression evaluated in the current Swift frame.
struct DAPDebugEvaluation: Identifiable, Equatable, Sendable {
    var id = UUID()
    var expression: String
    var result: String
}

/// A Swift debug session spoken to `lldb-dap` through ``DAPClient``.
///
/// The sequence is the one the spike proved: `initialize`, `launch` with `stopOnEntry`,
/// `initialized`, `setBreakpoints`, `configurationDone`, continue past the entry `SIGSTOP`,
/// then the breakpoint stop. Later stops, steps and output arrive on the event pump.
@MainActor
@Observable
final class DAPDebugSession: IDEDebugSession {
    /// Settable so tests can simulate an active session without spawning an adapter process.
    var state: IDEDebugSessionState = .idle
    private(set) var threads: [IDEDebugThread] = []
    private(set) var frames: [IDEDebugFrame] = []
    private(set) var variables: [IDEDebugVariable] = []
    private(set) var selectedThreadID: Int?
    private(set) var selectedFrameID: Int?
    private(set) var evaluations: [DAPDebugEvaluation] = []
    var evaluationDraft = ""
    let console = IDEDebugConsoleLog()

    /// The stopped file, so the editor can show the line.
    var onStopped: ((_ file: URL, _ line: Int) -> Void)?
    /// A remove-once-hit breakpoint stopped.
    var onBreakpointRemoved: ((_ id: UUID) -> Void)?
    /// Stop where a Swift error is thrown (lldb only). Read at launch and on every breakpoint change.
    var breaksOnSwiftThrow = false

    @ObservationIgnored private var client: DAPClient?
    @ObservationIgnored private var parentClient: DAPClient?
    @ObservationIgnored private var server: SubprocessHandle?
    @ObservationIgnored private var parentTask: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var breakpointPaths: Set<String> = []
    @ObservationIgnored private var adapter = DAPLineBreakpoint.Adapter.lldb
    /// Whether the program was running before the session, so it must outlive it.
    @ObservationIgnored private var isAttached = false
    @ObservationIgnored private var onDetach: (@MainActor () -> Void)?
    /// What each adapter breakpoint id stands for, to know which one a stop hit.
    @ObservationIgnored private var placed: [Int: (path: String, breakpoint: DAPLineBreakpoint)] = [:]
    /// The last breakpoints asked for, by the path as written.
    @ObservationIgnored private var requested: [String: [DAPLineBreakpoint]] = [:]
    /// Hit-count breakpoints that have stopped once and are done for this session.
    @ObservationIgnored private var expired: Set<UUID> = []
    /// lldb matches a source path as text, so each file is sent under all its spellings.
    @ObservationIgnored private var sendsPathSpellings = false
    @ObservationIgnored private var preferredSourcePath: String?
    @ObservationIgnored private var stopRevision = 0
    @ObservationIgnored private var adapterGeneration = 0

    var isActive: Bool {
        switch state {
        case .idle, .terminated, .failed: return false
        default: return true
        }
    }

    /// The Debug tool window keeps showing this session after it ends, until a Java session replaces it.
    var presentsDebugger: Bool {
        if case .idle = state { return false }
        return true
    }

    var isStopped: Bool {
        if case .stopped = state { return true }
        return false
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    /// Shown while SwiftPM builds, before `lldb-dap` starts.
    func beginLaunch(of name: String, verb: String = "Building") {
        cancelAdapter()
        clearStack()
        evaluations = []
        state = .launching
        console.reset()
        console.appendNote(verb + " \(name)…")
    }

    func noteFailure(_ message: String) {
        state = .failed(message)
        console.appendNote(message)
    }

    /// Starts `lldb-dap`, sets the line breakpoints, and continues past the entry stop.
    /// `arguments` are the program's argv, such as `xctest -XCTest Class/method bundle`.
    func launch(
        adapterPath: String, program: URL, workingDirectory: URL, lineBreakpoints: [String: [DAPLineBreakpoint]],
        arguments: [String] = [], environment: [String: String] = [:]
    ) async {
        cancelAdapter()
        let generation = adapterGeneration
        clearStack()
        if case .launching = state {
            console.appendNote("Launching \(program.lastPathComponent)")
        } else {
            evaluations = []
            state = .launching
            console.reset()
            console.appendNote("Launching \(program.lastPathComponent)")
        }
        do {
            let client = try DAPClient.make(adapterPath: adapterPath, workingDirectory: workingDirectory)
            self.client = client
            try await client.initialize()
            var launchArguments: [String: Any] = [
                "program": program.path,
                "cwd": workingDirectory.path,
                "stopOnEntry": true,
                "args": arguments
            ]
            if !environment.isEmpty {
                launchArguments["env"] = environment.map { "\($0.key)=\($0.value)" }.sorted()
            }
            let launchSeq = client.send(command: "launch", arguments: launchArguments)
            _ = try await client.event("initialized", seconds: 15)
            guard adapterGeneration == generation else { return }
            try await sendInitialBreakpoints(client, lineBreakpoints)
            let doneSeq = client.send(command: "configurationDone", arguments: [:])
            let entry = try await client.event("stopped", seconds: 20)
            _ = try await client.finish(doneSeq, command: "configurationDone", seconds: 10)
            _ = try await client.finish(launchSeq, command: "launch", seconds: 5)
            guard adapterGeneration == generation else { return }
            guard let threadID = entry.body?.int("threadId") else {
                throw DAPClientError.failed("entry stop had no thread id")
            }
            selectedThreadID = threadID
            state = .running
            startEventPump()
            _ = try await client.request("continue", ["threadId": threadID], seconds: 15)
        } catch {
            guard adapterGeneration == generation else { return }
            noteFailure(String(describing: error))
            cancelAdapter()
        }
    }

    /// What lldb is sent between `initialized` and `configurationDone`.
    private func sendInitialBreakpoints(
        _ client: DAPClient, _ lineBreakpoints: [String: [DAPLineBreakpoint]]
    ) async throws {
        sendsPathSpellings = true
        adapter = .lldb
        requested = lineBreakpoints
        expired = []
        let spelled = spelledBreakpoints(lineBreakpoints)
        breakpointPaths = Set(spelled.keys)
        var bound: [String: Set<Int>] = [:]
        for (path, entries) in spelled {
            bound[path] = try await setBreakpoints(client, path: path, entries: entries)
        }
        // Only one spelling is expected to bind, so a line is reported when none did.
        for (path, entries) in lineBreakpoints {
            let lines = entries.filter { $0.request(path: path, adapter: .lldb) != nil }.map(\.line)
            let spellings = Self.sourceSpellings(path)
            let missing = lines.filter { line in !spellings.contains { bound[$0]?.contains(line) == true } }
            if !missing.isEmpty { console.appendNote("breakpoint \(path) lines \(missing) not bound") }
        }
        if lineBreakpoints.isEmpty {
            console.appendNote("No line breakpoints")
        }
        if breaksOnSwiftThrow { try await setSwiftThrowBreakpoint(client) }
    }

    /// Attaches to a running process of this user. Ending the session detaches and leaves it running.
    /// `onDetach` runs when the session lets the process go, for a caller that started it.
    func attach(
        adapterPath: String, processID: Int32, name: String, lineBreakpoints: [String: [DAPLineBreakpoint]],
        onDetach: (@MainActor () -> Void)? = nil
    ) async {
        cancelAdapter()
        self.onDetach = onDetach
        let generation = adapterGeneration
        clearStack()
        if case .launching = state {} else {
            evaluations = []
            state = .launching
            console.reset()
        }
        console.appendNote("Attaching to \(name) (\(processID))")
        do {
            let client = try DAPClient.make(adapterPath: adapterPath, workingDirectory: URL(fileURLWithPath: "/"))
            self.client = client
            try await client.initialize()
            let attachSeq = client.send(command: "attach", arguments: ["pid": Int(processID), "stopOnEntry": true])
            // Set before the reply, so that stopping now still detaches.
            isAttached = true
            _ = try await client.event("initialized", seconds: 30)
            guard adapterGeneration == generation else { return }
            try await sendInitialBreakpoints(client, lineBreakpoints)
            let doneSeq = client.send(command: "configurationDone", arguments: [:])
            let entry = try await client.event("stopped", seconds: 30)
            _ = try await client.finish(doneSeq, command: "configurationDone", seconds: 10)
            _ = try await client.finish(attachSeq, command: "attach", seconds: 10)
            guard adapterGeneration == generation else { return }
            guard let threadID = entry.body?.int("threadId") else {
                throw DAPClientError.failed("the attach stop had no thread id")
            }
            selectedThreadID = threadID
            state = .running
            startEventPump()
            _ = try await client.request("continue", ["threadId": threadID], seconds: 15)
            console.appendNote("Attached. Stop detaches and leaves the program running.")
        } catch {
            guard adapterGeneration == generation else { return }
            noteFailure("Could not attach to \(name): \(error)")
            cancelAdapter()
        }
    }

    /// Starts js-debug, then the child connection it asks for, and stops on the file's breakpoints.
    ///
    /// The server listens on a port. The first connection launches the program and receives
    /// `startDebugging`. The second connection, carrying `__pendingTargetId`, is the one that stops.
    func launchJavaScript(
        node: String, serverScript: URL, program: URL, workingDirectory: URL,
        lineBreakpoints: [String: [DAPLineBreakpoint]]
    ) async {
        cancelAdapter()
        let generation = adapterGeneration
        clearStack()
        preferredSourcePath = program.path
        sendsPathSpellings = false
        adapter = .javaScript
        requested = lineBreakpoints
        expired = []
        if case .launching = state {
            console.appendNote("Launching \(program.lastPathComponent)")
        } else {
            evaluations = []
            state = .launching
            console.reset()
            console.appendNote("Launching \(program.lastPathComponent)")
        }
        do {
            let endpoint = try await startJavaScriptServer(node: node, serverScript: serverScript)
            guard adapterGeneration == generation else { return }
            let parent = try DAPClient.connect(host: endpoint.host, port: endpoint.port)
            parentClient = parent
            try await prepare(parent, adapterID: "pwa-node")
            try await sendLineBreakpoints(parent, linesByPath: lineBreakpoints)
            _ = try await parent.request("configurationDone", [:], seconds: 10)
            _ = try await parent.request("launch", [
                "type": "pwa-node",
                "request": "launch",
                "name": program.lastPathComponent,
                "program": program.path,
                "cwd": workingDirectory.path,
                "stopOnEntry": false
            ], seconds: 20)
            let start = try await parent.reverseRequest("startDebugging", seconds: 15)
            guard adapterGeneration == generation else { return }
            guard let command = start.string("command"), let requestSeq = start.int("seq"),
                  let configuration = start.object("arguments")?.object("configuration")?.jsonObject() as? [String: Any]
            else { throw DAPClientError.failed("startDebugging had no target") }
            parent.respond(requestSeq: requestSeq, command: command)
            startParentPump(parent)
            let child = try DAPClient.connect(host: endpoint.host, port: endpoint.port)
            client = child
            try await prepare(child, adapterID: "pwa-node")
            guard adapterGeneration == generation else { return }
            breakpointPaths = Set(lineBreakpoints.keys)
            try await sendLineBreakpoints(child, linesByPath: lineBreakpoints)
            _ = try await child.request("configurationDone", [:], seconds: 10)
            _ = try await child.request("launch", configuration, seconds: 20)
            guard adapterGeneration == generation else { return }
            state = .running
            startEventPump()
        } catch {
            guard adapterGeneration == generation else { return }
            noteFailure(String(describing: error))
            cancelAdapter()
        }
    }

    /// Every spelling of the file at `path`: as written, and with each leading part replaced by its
    /// realpath. Which one lldb needs depends on the build: `swiftc` records the path it was given,
    /// `swift build` the package root's realpath followed by the path inside the package, links and all.
    static func sourceSpellings(_ path: String) -> [String] {
        var spellings = [path]
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        var prefix = path as NSString
        var rest: [String] = []
        while prefix.length > 1 {
            if realpath(prefix as String, &buffer) != nil {
                let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                let spelling = rest.reduce(String(decoding: bytes, as: UTF8.self)) { ($0 as NSString).appendingPathComponent($1) }
                if !spellings.contains(spelling) { spellings.append(spelling) }
            }
            rest.insert(prefix.lastPathComponent, at: 0)
            prefix = prefix.deletingLastPathComponent as NSString
        }
        return spellings
    }

    private func spelledBreakpoints(
        _ entriesByPath: [String: [DAPLineBreakpoint]]
    ) -> [String: [DAPLineBreakpoint]] {
        guard sendsPathSpellings else { return entriesByPath }
        var spelled: [String: [DAPLineBreakpoint]] = [:]
        for (path, entries) in entriesByPath {
            for spelling in Self.sourceSpellings(path) {
                var existing = spelled[spelling] ?? []
                for entry in entries where !existing.contains(where: { $0.line == entry.line }) { existing.append(entry) }
                spelled[spelling] = existing
            }
        }
        return spelled
    }

    func resume() { sendStepping("continue") }
    func pause() { sendStepping("pause", running: false) }
    func stepOver() { sendStepping("next") }
    func stepInto() { sendStepping("stepIn") }
    func stepOut() { sendStepping("stepOut") }

    func stop() {
        let active = client != nil || isActive
        cancelAdapter()
        clearStack()
        if active { state = .terminated }
    }

    /// Hides this session so the Java debugger owns the tool window.
    func retire() {
        cancelAdapter()
        clearStack()
        evaluations = []
        state = .idle
    }

    func selectThread(_ id: Int) {
        selectedThreadID = id
        Task { await reloadFrames(threadID: id) }
    }

    func selectFrame(_ id: Int) {
        selectedFrameID = id
        Task { await reloadVariables(frameID: id) }
    }

    func evaluate(_ expression: String) async -> String? {
        guard let client, let frameID = selectedFrameID else { return nil }
        do {
            let response = try await client.request("evaluate", [
                "expression": expression,
                "frameId": frameID,
                "context": "repl"
            ], seconds: 20)
            return response.body?.string("result")
        } catch {
            return String(describing: error)
        }
    }

    func submitEvaluation() async {
        let expression = evaluationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty else { return }
        let result = await evaluate(expression) ?? ""
        evaluations.insert(DAPDebugEvaluation(expression: expression, result: result), at: 0)
        if evaluations.count > 30 { evaluations.removeLast(evaluations.count - 30) }
    }

    func clearEvaluations() { evaluations = [] }

    func setLineBreakpoints(_ entriesByPath: [String: [DAPLineBreakpoint]]) async {
        requested = entriesByPath
        guard let client else { return }
        let spelled = spelledBreakpoints(entriesByPath)
        let paths = breakpointPaths.union(spelled.keys)
        breakpointPaths = Set(spelled.keys)
        for path in paths {
            _ = try? await setBreakpoints(client, path: path, entries: spelled[path] ?? [])
        }
        if adapter == .lldb { try? await setSwiftThrowBreakpoint(client) }
    }

    /// Replaces a file's breakpoints and returns the lines the adapter placed.
    @discardableResult
    private func setBreakpoints(
        _ client: DAPClient, path: String, entries: [DAPLineBreakpoint]
    ) async throws -> Set<Int> {
        let sent = entries.filter { !expired.contains($0.id) }
            .compactMap { entry in entry.request(path: path, adapter: adapter).map { (entry, $0) } }
        let response = try await client.request("setBreakpoints", [
            "source": ["path": path],
            "breakpoints": sent.map(\.1)
        ], seconds: 10)
        placed = placed.filter { $0.value.path != path }
        var bound: Set<Int> = []
        for ((entry, _), result) in zip(sent, response.body?.array("breakpoints") ?? []) {
            if let id = result.int("id") { placed[id] = (path, entry) }
            if result.bool("verified") == true { bound.insert(entry.line) }
        }
        return bound
    }

    private func setSwiftThrowBreakpoint(_ client: DAPClient) async throws {
        _ = try await client.request(
            "setExceptionBreakpoints", ["filters": breaksOnSwiftThrow ? ["swift_throw"] : []], seconds: 10)
    }

    /// Logs, expires and removes the breakpoints a stop hit.
    private func noteHits(_ ids: [Int]) async {
        for (path, entry) in ids.compactMap({ placed[$0] }) {
            if entry.logsHit { console.append(stream: .log, text: entry.hitNote(path: path), partial: false) }
            if let expression = entry.logExpression {
                let value = await evaluate(expression) ?? ""
                console.append(stream: .log, text: "\(expression) = \(value)", partial: false)
            }
            if entry.removeOnceHit {
                expired.insert(entry.id)
                onBreakpointRemoved?(entry.id)
            } else if entry.hitCount != nil {
                expired.insert(entry.id)
                await setLineBreakpoints(requested)
            }
        }
    }

    private func sendStepping(_ command: String, running: Bool = true) {
        guard let client, let threadID = selectedThreadID else { return }
        let previousState = state
        let previousVariables = variables
        if running {
            guard isStopped else { return }
            stopRevision += 1
            state = .running
            variables = []
        }
        let revision = stopRevision
        Task {
            do {
                _ = try await client.request(command, ["threadId": threadID], seconds: 30)
            } catch {
                guard self.client === client, stopRevision == revision, isActive else { return }
                if running {
                    state = previousState
                    variables = previousVariables
                }
                console.appendNote("Debugger command \(command) failed: \(error)")
            }
        }
    }

    private func startEventPump() {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard let client = self.client else { return }
                do {
                    let event = try await client.nextEvent(seconds: 30)
                    guard !Task.isCancelled, self.client === client else { return }
                    await self.handle(event)
                } catch DAPClientError.timeout {
                    guard !Task.isCancelled, self.client === client else { return }
                    if client.adapterIsFinished {
                        if case .failed = self.state { return }
                        self.state = .terminated
                        self.console.appendNote("lldb-dap exited")
                        return
                    }
                } catch {
                    if !Task.isCancelled, self.isActive, !self.isFailed {
                        self.noteFailure(String(describing: error))
                    }
                    return
                }
            }
        }
    }

    private func handle(_ event: DAPValue) async {
        switch event.string("event") {
        case "stopped":
            await applyStop(event)
        case "output":
            let text = event.body?.string("output") ?? ""
            guard !text.isEmpty else { return }
            let stream: IDEDebugConsoleLog.Stream = event.body?.string("category") == "stderr" ? .err : .out
            console.append(stream: stream, text: text, partial: !text.hasSuffix("\n"))
        case "terminated":
            state = .terminated
            console.appendNote("Debug session ended")
        case "exited":
            let code = event.body?.int("exitCode")
            console.appendNote("Process exited\(code.map { " with code \($0)" } ?? "")")
            state = .terminated
        default:
            break
        }
    }

    private func applyStop(_ event: DAPValue) async {
        let reason = event.body?.string("reason") ?? "stopped"
        guard let client, let threadID = event.body?.int("threadId") else { return }
        stopRevision += 1
        let revision = stopRevision
        selectedThreadID = threadID
        do {
            let listed = try await client.request("threads", [:], seconds: 10)
            guard self.client === client, stopRevision == revision else { return }
            threads = (listed.body?.array("threads") ?? []).compactMap { thread in
                guard let id = thread.int("id") else { return nil }
                return IDEDebugThread(id: id, name: thread.string("name") ?? "Thread \(id)")
            }
            await reloadFrames(threadID: threadID)
            guard self.client === client, stopRevision == revision, !isFailed else { return }
            let frame = preferredFrame()
            let file = frame?.file
            let line = frame?.line ?? frames.first?.line ?? 0
            state = .stopped(file: file, line: line, reason: reason)
            if let file { onStopped?(file, line) }
            await noteHits((event.body?.array("hitBreakpointIds") ?? []).compactMap(\.intValue))
        } catch {
            guard self.client === client, stopRevision == revision else { return }
            noteFailure(String(describing: error))
        }
    }

    /// The frame the editor shows: the one in the file being debugged, else the first with a source.
    private func preferredFrame() -> IDEDebugFrame? {
        if let preferredSourcePath, let frame = frames.first(where: { $0.file?.path == preferredSourcePath }) {
            return frame
        }
        return frames.first { $0.file != nil }
    }

    private func reloadFrames(threadID: Int) async {
        guard let client else { return }
        let revision = stopRevision
        do {
            let response = try await client.request("stackTrace", [
                "threadId": threadID,
                "startFrame": 0,
                "levels": 40
            ], seconds: 15)
            guard self.client === client, stopRevision == revision, selectedThreadID == threadID else { return }
            frames = (response.body?.array("stackFrames") ?? []).compactMap { frame in
                guard let id = frame.int("id") else { return nil }
                let path = frame.object("source")?.string("path")
                return IDEDebugFrame(
                    id: id,
                    name: frame.string("name") ?? "",
                    file: path.map { URL(fileURLWithPath: $0) },
                    line: frame.int("line") ?? 0
                )
            }
            frames = Self.foldingMacroExpansions(
                frames, sources: [preferredSourcePath].compactMap(\.self) + breakpointPaths.sorted())
            let selected = preferredFrame() ?? frames.first
            selectedFrameID = selected?.id
            if let id = selected?.id { await reloadVariables(frameID: id) }
        } catch {
            guard self.client === client, stopRevision == revision, selectedThreadID == threadID else { return }
            noteFailure(String(describing: error))
        }
    }

    /// Where a Swift macro expansion frame came from. lldb names it
    /// `freestanding macro expansion #1 of expect in module M file F.swift line 6 column 9:7`.
    nonisolated static func macroExpansionSite(in name: String) -> (file: String, line: Int)? {
        guard name.contains("macro expansion"),
              let match = name.firstMatch(of: /file (.+?) line (\d+) column \d+/),
              let line = Int(match.2) else { return nil }
        return (String(match.1), line)
    }

    /// A breakpoint on a `#expect` line stops inside the expansion, which has no file on disk, and
    /// its caller often has none either (lldb answers with disassembly). The expansion loses its
    /// source and the caller gets the file and line the macro is written on, so the editor shows
    /// that line and the caller's locals. `sources` are the paths the file name is looked up in.
    nonisolated static func foldingMacroExpansions(_ frames: [IDEDebugFrame], sources: [String]) -> [IDEDebugFrame] {
        var folded = frames
        for index in folded.indices.dropLast() {
            guard let site = macroExpansionSite(in: folded[index].name),
                  let path = sources.first(where: { URL(fileURLWithPath: $0).lastPathComponent == site.file })
            else { continue }
            folded[index].file = nil
            folded[index + 1].file = URL(fileURLWithPath: path)
            folded[index + 1].line = site.line
        }
        return folded
    }

    private func reloadVariables(frameID: Int) async {
        guard let client else { return }
        let revision = stopRevision
        do {
            let loaded = try await loadVariables(frameID: frameID, client: client)
            guard self.client === client, stopRevision == revision, selectedFrameID == frameID else { return }
            variables = loaded
        } catch {
            guard self.client === client, stopRevision == revision, selectedFrameID == frameID else { return }
            noteFailure(String(describing: error))
        }
    }

    private func loadVariables(frameID: Int, client: DAPClient) async throws -> [IDEDebugVariable] {
        let scopes = try await client.request("scopes", ["frameId": frameID], seconds: 15)
        var collected: [IDEDebugVariable] = []
        for scope in scopes.body?.array("scopes") ?? [] {
            let scopeName = scope.string("name") ?? ""
            if scopeName == "Registers" { continue }
            guard let reference = scope.int("variablesReference"), reference > 0 else { continue }
            let listed = try await client.request("variables", ["variablesReference": reference], seconds: 15)
            for variable in listed.body?.array("variables") ?? [] {
                let name = variable.string("name") ?? ""
                guard !name.isEmpty else { continue }
                collected.append(IDEDebugVariable(
                    name: name,
                    type: variable.string("type") ?? "",
                    value: variable.string("value") ?? "",
                    variablesReference: variable.int("variablesReference") ?? 0
                ))
            }
        }
        return collected
    }

    private func clearStack() {
        threads = []
        frames = []
        variables = []
        selectedThreadID = nil
        selectedFrameID = nil
        breakpointPaths = []
        placed = [:]
        preferredSourcePath = nil
    }

    private func prepare(_ client: DAPClient, adapterID: String) async throws {
        _ = try await client.request("initialize", [
            "clientID": "umbra",
            "clientName": "Umbra",
            "adapterID": adapterID,
            "pathFormat": "path",
            "linesStartAt1": true,
            "columnsStartAt1": true,
            "supportsVariableType": true
        ], seconds: 15)
        _ = try await client.event("initialized", seconds: 10)
    }

    private func sendLineBreakpoints(
        _ client: DAPClient, linesByPath: [String: [DAPLineBreakpoint]]
    ) async throws {
        for (path, entries) in linesByPath where !entries.isEmpty {
            try await setBreakpoints(client, path: path, entries: entries)
        }
    }

    private func startJavaScriptServer(node: String, serverScript: URL) async throws -> (host: String, port: UInt16) {
        let box = JSDebugListenBox()
        var request = SubprocessRequest(executable: node, arguments: [serverScript.path, "0"])
        request.workingDirectory = serverScript.deletingLastPathComponent().deletingLastPathComponent()
        request.standardInput = .closed
        request.stdoutCapture = .discard
        request.stderrCapture = .bounded(head: 8_000, tail: 4_000)
        request.processGroup = true
        request.killGroupOnExit = true
        request.terminationGrace = .seconds(2)
        let handle = try SubprocessRunner.start(request) { data, source in
            guard source == .stdout else { return }
            box.append(data)
        }
        server = handle
        return try await box.endpoint(timeout: 15)
    }

    private func startParentPump(_ parent: DAPClient) {
        parentTask?.cancel()
        parentTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await parent.nextMessage(seconds: 30)
                    if message.string("type") == "request",
                       let command = message.string("command"),
                       let seq = message.int("seq") {
                        parent.respond(requestSeq: seq, command: command)
                    }
                } catch DAPClientError.timeout {
                    if parent.adapterIsFinished { return }
                } catch {
                    return
                }
            }
            _ = self
        }
    }

    /// Killing the adapter's process group while attached can take the program with it, so it is
    /// asked to let go first.
    private static func detach(_ client: DAPClient) {
        let seq = client.send(command: "disconnect", arguments: ["terminateDebuggee": false])
        Task {
            _ = try? await client.finish(seq, command: "disconnect", seconds: 5)
            client.stop()
        }
    }

    private func cancelAdapter() {
        adapterGeneration += 1
        eventTask?.cancel()
        eventTask = nil
        parentTask?.cancel()
        parentTask = nil
        if isAttached, let client { Self.detach(client) } else { client?.stop() }
        isAttached = false
        let detached = onDetach
        onDetach = nil
        detached?()
        parentClient?.stop()
        server?.terminate()
        client = nil
        parentClient = nil
        server = nil
    }
}

/// Collects js-debug's "Debug server listening at host:port" line.
private final class JSDebugListenBox: @unchecked Sendable {
    private final class Waiter {
        let continuation: CheckedContinuation<(String, UInt16), Error>
        private let lock = NSLock()
        private var resumed = false
        init(_ continuation: CheckedContinuation<(String, UInt16), Error>) { self.continuation = continuation }
        var isResumed: Bool { lock.withLock { resumed } }
        func resume(returning value: (String, UInt16)) {
            let go: Bool = lock.withLock {
                if resumed { return false }
                resumed = true
                return true
            }
            if go { continuation.resume(returning: value) }
        }
        func resume(throwing error: Error) {
            let go: Bool = lock.withLock {
                if resumed { return false }
                resumed = true
                return true
            }
            if go { continuation.resume(throwing: error) }
        }
    }

    private let lock = NSLock()
    private var buffer = Data()
    private var waiters: [Waiter] = []
    private var endpoint: (String, UInt16)?

    func append(_ data: Data) {
        let ready: (String, UInt16)? = lock.withLock {
            buffer.append(data)
            guard endpoint == nil, let text = String(data: buffer, encoding: .utf8) else { return nil }
            for line in text.split(whereSeparator: \.isNewline) {
                if let found = Self.endpoint(in: String(line)) {
                    endpoint = found
                    return found
                }
            }
            return nil
        }
        guard let ready else { return }
        let pending: [Waiter] = lock.withLock {
            let pending = waiters
            waiters = []
            return pending
        }
        pending.forEach { $0.resume(returning: ready) }
    }

    func endpoint(timeout: Double) async throws -> (String, UInt16) {
        if let endpoint = lock.withLock({ endpoint }) { return endpoint }
        return try await withCheckedThrowingContinuation { continuation in
            let waiter = Waiter(continuation)
            let already: (String, UInt16)? = lock.withLock {
                if let endpoint { return endpoint }
                waiters.append(waiter)
                return nil
            }
            if let already {
                waiter.resume(returning: already)
                return
            }
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                let giveUp: Bool = self.lock.withLock {
                    guard self.endpoint == nil, !waiter.isResumed else { return false }
                    self.waiters.removeAll { $0 === waiter }
                    return true
                }
                if giveUp { waiter.resume(throwing: DAPClientError.timeout("js-debug to listen")) }
            }
        }
    }

    static func endpoint(in line: String) -> (String, UInt16)? {
        guard let marker = line.range(of: "listening at ") else { return nil }
        let rest = line[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = rest.lastIndex(of: ":") else { return nil }
        let host = String(rest[..<colon])
        guard let port = UInt16(rest[rest.index(after: colon)...]), !host.isEmpty else { return nil }
        return (host, port)
    }
}
