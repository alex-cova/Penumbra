import Foundation
import SubprocessKit

/// Speaks to one `JavaAnalysisServer` (warm `javac`) over JSON lines on its stdio, through
/// SubprocessKit — never `Foundation.Process`.
///
/// The server starts lazily on the first request, restarts on crash with backoff, and shuts
/// down after `idleTimeout` without requests. Every request carries a numeric id; responses
/// are matched back to their sender, so a slow `check` never blocks `cancel` or `shutdown`.
public actor JavaAnalysisServerClient {
    /// Handle for an in-flight `check`: await it, or cancel just this request.
    public struct CheckHandle: Sendable {
        fileprivate let id: Int64
    }

    private let configuration: JavaAnalysisServerConfiguration
    private let idleTimeout: Duration

    private var nextID: Int64 = 1
    /// The last `configure` params per module id, replayed whenever the server (re)starts —
    /// a relaunch forgets every module, and callers must not reconfigure by hand.
    private var configuredModules: [String: [String: Any]] = [:]
    private var handle: SubprocessHandle?
    private var pump: LinePump?
    private var lineContinuation: AsyncStream<String>.Continuation?
    private var readerTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var pending: [Int64: CheckedContinuation<ServerResult, Error>] = [:]
    /// Requests written to the running server and not answered yet, awaited or not. When the server
    /// ends every one of them is failed, so nobody waits for an answer that cannot come.
    private var outstanding: Set<Int64> = []
    /// Responses that arrived before their `result(for:)` call (or after a cancellation).
    private var earlyResults: [Int64: Result<ServerResult, Error>] = [:]
    private var consecutiveFailures = 0

    /// JSON-decoded `result` of one response: `{"ok":true}`, `{"diagnostics":[…],"analyzed":true}` or
    /// `{"symbols":[…]}`.
    private struct ServerResult: Sendable {
        var ok = false
        var diagnostics: [JavaAnalysisServerDiagnostic] = []
        var analyzed = false
        var symbols: [JavaAnalysisSymbol] = []
        var usages: [JavaAnalysisUsage] = []
    }

    public init(configuration: JavaAnalysisServerConfiguration, idleTimeout: Duration = .seconds(600)) {
        self.configuration = configuration
        self.idleTimeout = idleTimeout
    }

    // MARK: - Requests

    /// Sends `configure` for a module. The server caches one file manager per module id, so
    /// calling this again with new paths re-resolves the module from scratch.
    public func configure(_ module: JavaAnalysisServerModule) async throws {
        var params: [String: Any] = [
            "moduleId": module.moduleId,
            "classpath": module.classpath.map(\.path),
            "sourcepath": module.sourcepath.map(\.path),
            "processorPath": module.processorPath.map(\.path),
            "options": module.options,
        ]
        if let release = module.release { params["release"] = String(release) }
        configuredModules[module.moduleId] = params
        let result = try await send(method: "configure", params: params)
        guard result.ok else {
            configuredModules.removeValue(forKey: module.moduleId)
            throw JavaAnalysisServerError.serverError("configure not acknowledged")
        }
    }

    /// Sends `check` without waiting: the returned handle selects this request in `result(for:)`
    /// and `cancel(_:)`.
    public func beginCheck(moduleId: String, file: URL, text: String, overlays: [JavaAnalysisServerOverlay] = []) async throws -> CheckHandle {
        var params: [String: Any] = [
            "moduleId": moduleId,
            "file": file.path,
            "text": text,
        ]
        if !overlays.isEmpty {
            params["overlays"] = overlays.map { ["file": $0.file.path, "text": $0.text] }
        }
        return CheckHandle(id: try await sendWithoutWaiting(method: "check", params: params))
    }

    /// The `check` result for a handle from `beginCheck`. Throws `cancelled` after `cancel(_:)`,
    /// `terminated` when the server died mid-request (the next request relaunches it).
    public func result(for handle: CheckHandle) async throws -> [JavaAnalysisServerDiagnostic] {
        try await response(for: handle).diagnostics
    }

    /// Like ``result(for:)``, with whether `javac` attributed the checked file.
    public func report(for handle: CheckHandle) async throws -> JavaAnalysisCheck {
        let result = try await response(for: handle)
        return JavaAnalysisCheck(diagnostics: result.diagnostics, analyzed: result.analyzed)
    }

    /// Sends `cancel` for a `check` handle and fails its waiter with `cancelled`. Best effort:
    /// an in-flight compilation still finishes on the server, but its response is dropped.
    public func cancel(_ handle: CheckHandle) {
        outstanding.remove(handle.id)
        // An answer that arrived first is dropped: the caller no longer wants it.
        earlyResults.removeValue(forKey: handle.id)
        pending.removeValue(forKey: handle.id)?.resume(throwing: JavaAnalysisServerError.cancelled)
        let params: [String: Any] = ["id": handle.id]
        Task { try? await self.send(method: "cancel", params: params) }
    }

    /// `beginCheck` plus `result(for:)`.
    public func check(moduleId: String, file: URL, text: String, overlays: [JavaAnalysisServerOverlay] = []) async throws -> [JavaAnalysisServerDiagnostic] {
        try await result(for: try await beginCheck(moduleId: moduleId, file: file, text: text, overlays: overlays))
    }

    /// `beginCheck` plus ``report(for:)``.
    public func checkReport(moduleId: String, file: URL, text: String, overlays: [JavaAnalysisServerOverlay] = []) async throws -> JavaAnalysisCheck {
        try await report(for: try await beginCheck(moduleId: moduleId, file: file, text: text, overlays: overlays))
    }

    /// The symbols `javac` resolves at `positions` (UTF-16 offsets into `text`). A position with
    /// no symbol is absent. Runs the same warm server as `check`.
    /// Every use of the element at `position` in `file`, across the module's sourcepath:
    /// the Find Usages oracle. The returned `file` values are absolute paths; compare
    /// `(file, offset)` against provider locations, dropping the declaration spans first.
    /// The module compiles from disk (`text` must match it and only locates the caret), so
    /// `module-info.java` applies.
    public func usages(moduleId: String, file: URL, text: String, position: Int) async throws -> [JavaAnalysisUsage] {
        let params: [String: Any] = ["moduleId": moduleId, "file": file.path, "text": text, "position": position]
        return try await send(method: "usages", params: params).usages
    }

    public func attribute(moduleId: String, file: URL, text: String, positions: [Int]) async throws -> [JavaAnalysisSymbol] {
        let params: [String: Any] = [
            "moduleId": moduleId,
            "file": file.path,
            "text": text,
            "positions": positions,
        ]
        return try await send(method: "attribute", params: params).symbols
    }

    /// Shuts the server down now (a drained `shutdown`: in-flight checks answer first). A later
    /// request relaunches it. A no-op when it was never started.
    public func shutdown() async {
        idleTask?.cancel()
        idleTask = nil
        guard let handle else { return }
        _ = try? await send(method: "shutdown", params: [:])
        handle.closeInput()
        await serverDidExit(handle, result: await handle.result)
    }

    // MARK: - Transport

    private func send(method: String, params: [String: Any]) async throws -> ServerResult {
        try await response(for: CheckHandle(id: try await sendWithoutWaiting(method: method, params: params)))
    }

    private func response(for handle: CheckHandle) async throws -> ServerResult {
        if let early = earlyResults.removeValue(forKey: handle.id) {
            rescheduleIdleShutdown()
            return try early.get()
        }
        // Cancelled, or answered and already read: nothing will come for it, so do not wait.
        guard outstanding.contains(handle.id) else { throw JavaAnalysisServerError.cancelled }
        do {
            let result = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ServerResult, Error>) in
                    pending[handle.id] = continuation
                }
            } onCancel: {
                Task { await self.cancel(handle) }
            }
            rescheduleIdleShutdown()
            return result
        } catch {
            rescheduleIdleShutdown()
            throw error
        }
    }

    /// Writes one request line, relaunching a dead server once. Returns the request id; the
    /// caller owns awaiting (or cancelling) the response.
    private func sendWithoutWaiting(method: String, params: [String: Any]) async throws -> Int64 {
        for attempt in 0...1 {
            try await ensureRunning()
            let id = nextID
            nextID += 1
            let request: [String: Any] = ["id": id, "method": method, "params": params]
            // JSONSerialization writes without spaces; the server reads line-delimited frames.
            let line = String(data: try JSONSerialization.data(withJSONObject: request), encoding: .utf8)! + "\n"
            handle?.write(Data(line.utf8))
            // The server may have died between `ensureRunning` and the write: its monitor fails
            // the waiter, and the second attempt goes to a fresh process.
            if attempt == 0, let handle, handle.isFinished { continue }
            outstanding.insert(id)
            idleTask?.cancel()
            idleTask = nil
            return id
        }
        throw JavaAnalysisServerError.terminated("server would not stay up")
    }

    private func ensureRunning() async throws {
        // Another request may launch a server at either `await`, so look again after each.
        while let handle {
            guard handle.isFinished else { return }
            await serverDidExit(handle, result: await handle.result)
        }
        if consecutiveFailures > 0 {
            let backoffMs = min(250 * Int(pow(2.0, Double(consecutiveFailures - 1))), 5000)
            try? await Task.sleep(for: .milliseconds(backoffMs))
            if handle != nil { return try await ensureRunning() }
        }
        var request = SubprocessRequest(
            executable: configuration.javaExecutable.path,
            arguments: ["-Xmx\(configuration.maxHeapMB)m", "-jar", configuration.jarURL.path]
        )
        request.standardInput = .interactive
        request.stdoutCapture = .discard
        request.stderrCapture = .discard
        let pump = LinePump()
        self.pump = pump
        let (lines, continuation) = AsyncStream<String>.makeStream()
        lineContinuation = continuation
        do {
            handle = try SubprocessRunner.start(request, onOutput: { data, source in
                pump.received(data, from: source, into: continuation)
            })
        } catch {
            self.pump = nil
            lineContinuation = nil
            continuation.finish()
            consecutiveFailures += 1
            throw JavaAnalysisServerError.launchFailed(error.localizedDescription)
        }
        consecutiveFailures = 0
        startReader(stream: lines)
        startMonitor()
        try await replayConfigurations()
    }

    private func replayConfigurations() async throws {
        for (moduleId, params) in configuredModules {
            let result = try await send(method: "configure", params: params)
            guard result.ok else {
                throw JavaAnalysisServerError.serverError("configure not acknowledged for \(moduleId)")
            }
        }
    }

    private func startReader(stream: AsyncStream<String>) {
        readerTask?.cancel()
        readerTask = Task { await self.readLoop(stream: stream) }
    }

    private func startMonitor() {
        monitorTask?.cancel()
        guard let handle else { return }
        monitorTask = Task { [weak self] in
            let result = await handle.result
            guard let self else { return }
            await self.serverDidExit(handle, result: result)
        }
    }

    /// Ends one server's life once, whoever notices first (its monitor, `shutdown`, the next request):
    /// reads the answers it still wrote, then fails what it left unanswered.
    private func serverDidExit(_ exited: SubprocessHandle, result: SubprocessResult) async {
        guard handle === exited else { return }
        lineContinuation?.finish()
        await readerTask?.value
        guard handle === exited else { return }
        if result.exit.succeeded {
            consecutiveFailures = 0
        } else {
            consecutiveFailures += 1
        }
        let tail = pump?.stderrTail ?? ""
        cleanupAfterExit()
        let detail = tail.isEmpty ? "exit \(result.exit.status)" : String(tail.suffix(2000))
        failOutstanding(with: JavaAnalysisServerError.terminated("analysis server exited (\(detail))"))
    }

    private func cleanupAfterExit() {
        handle = nil
        pump = nil
        readerTask?.cancel()
        readerTask = nil
        monitorTask?.cancel()
        monitorTask = nil
        lineContinuation?.finish()
        lineContinuation = nil
    }

    private func failOutstanding(with error: Error) {
        let unanswered = outstanding
        outstanding = []
        for id in unanswered {
            if let continuation = pending.removeValue(forKey: id) {
                continuation.resume(throwing: error)
            } else {
                rememberEarly(id, .failure(error))
            }
        }
    }

    /// Keeps responses that arrived before their waiter, bounded so abandoned ids can't grow it.
    private func rememberEarly(_ id: Int64, _ result: Result<ServerResult, Error>) {
        if earlyResults.count > 64 { earlyResults.removeAll() }
        earlyResults[id] = result
    }

    private func readLoop(stream: AsyncStream<String>) async {
        for await line in stream {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = (object["id"] as? NSNumber)?.int64Value
            // The answer to a cancelled request is dropped here.
            guard let id, outstanding.remove(id) != nil else { continue }
            if let continuation = pending.removeValue(forKey: id) {
                continuation.resume(with: decodeResponse(object))
            } else {
                rememberEarly(id, decodeResponse(object))
            }
            // Responses without an id answer no request; they are server bugs, ignored.
        }
    }

    private func decodeResponse(_ object: [String: Any]) -> Result<ServerResult, Error> {
        if let error = object["error"] as? [String: Any] {
            return .failure(JavaAnalysisServerError.serverError(error["message"] as? String ?? "unknown error"))
        }
        guard let result = object["result"] as? [String: Any] else {
            return .failure(JavaAnalysisServerError.serverError("response has neither result nor error"))
        }
        var decoded = ServerResult()
        decoded.ok = (result["ok"] as? NSNumber)?.boolValue ?? false
        if let items = result["diagnostics"] as? [[String: Any]] {
            decoded.diagnostics = items.compactMap(Self.decodeDiagnostic)
            decoded.analyzed = (result["analyzed"] as? NSNumber)?.boolValue ?? false
            decoded.ok = true
        }
        if let items = result["symbols"] as? [[String: Any]] {
            decoded.symbols = items.compactMap(Self.decodeSymbol)
            decoded.ok = true
        }
        if let items = result["usages"] as? [[String: Any]] {
            decoded.usages = items.compactMap(Self.decodeUsage)
            decoded.ok = true
        }
        return .success(decoded)
    }

    private static func decodeUsage(_ object: [String: Any]) -> JavaAnalysisUsage? {
        guard let file = object["file"] as? String,
              let offset = (object["offset"] as? NSNumber)?.intValue,
              let length = (object["length"] as? NSNumber)?.intValue,
              let line = (object["line"] as? NSNumber)?.intValue,
              let column = (object["column"] as? NSNumber)?.intValue else { return nil }
        return JavaAnalysisUsage(file: file, offset: offset, length: length, line: line, column: column)
    }

    private static func decodeSymbol(_ object: [String: Any]) -> JavaAnalysisSymbol? {
        guard let position = (object["position"] as? NSNumber)?.intValue,
              let kind = object["kind"] as? String,
              let name = object["name"] as? String,
              let qualified = object["qualified"] as? String else { return nil }
        return JavaAnalysisSymbol(
            position: position,
            kind: kind,
            name: name,
            qualified: qualified,
            declarationFile: object["declarationFile"] as? String,
            declarationStartLine: (object["declarationStartLine"] as? NSNumber)?.intValue,
            declarationEndLine: (object["declarationEndLine"] as? NSNumber)?.intValue
        )
    }

    private static func decodeDiagnostic(_ object: [String: Any]) -> JavaAnalysisServerDiagnostic? {
        guard let key = object["key"] as? String,
              let severityString = object["severity"] as? String,
              let severity = JavaAnalysisServerDiagnostic.Severity(rawValue: severityString),
              let message = object["message"] as? String else { return nil }
        return JavaAnalysisServerDiagnostic(
            key: key,
            severity: severity,
            start: (object["start"] as? NSNumber)?.intValue,
            end: (object["end"] as? NSNumber)?.intValue,
            line: (object["line"] as? NSNumber)?.intValue,
            column: (object["column"] as? NSNumber)?.intValue,
            file: object["file"] as? String,
            message: message
        )
    }

    private func rescheduleIdleShutdown() {
        idleTask?.cancel()
        guard idleTimeout > .zero else { return }
        idleTask = Task {
            try? await Task.sleep(for: self.idleTimeout)
            guard !Task.isCancelled else { return }
            await self.shutdownIfIdle()
        }
    }

    private func shutdownIfIdle() async {
        guard pending.isEmpty else {
            rescheduleIdleShutdown()
            return
        }
        // This runs in the idle task, and `shutdown` cancels that task: it must not cancel itself.
        idleTask = nil
        await shutdown()
    }
}

/// Splits the server's stdout byte stream into lines and keeps a bounded stderr tail for crash
/// reports. One instance per launched process: it is captured by SubprocessKit's Sendable
/// output closure and mutated under a lock.
private final class LinePump: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder = UTF8ChunkDecoder()
    private var lineBuffer = ""
    private var stderrText = ""

    var stderrTail: String { lock.withLock { stderrText } }

    func received(_ data: Data, from source: SubprocessOutputSource, into continuation: AsyncStream<String>.Continuation) {
        switch source {
        case .stdout:
            let lines: [String] = lock.withLock {
                lineBuffer += decoder.feed(data)
                var lines: [String] = []
                while let newline = lineBuffer.firstIndex(of: "\n") {
                    lines.append(String(lineBuffer[..<newline]))
                    lineBuffer = String(lineBuffer[lineBuffer.index(after: newline)...])
                }
                return lines
            }
            for line in lines { continuation.yield(line) }
        case .stderr:
            lock.withLock {
                stderrText += String(decoding: data, as: UTF8.self)
                if stderrText.count > 8192 { stderrText = String(stderrText.suffix(8192)) }
            }
        }
    }
}
