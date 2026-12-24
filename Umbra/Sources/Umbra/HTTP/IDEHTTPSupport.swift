import Foundation
import Observation
import SwiftUI

extension Color {
    /// Status colour for an HTTP response: 2xx green, 3xx blue, 4xx yellow, 5xx red, otherwise nil.
    static func httpStatus(_ code: Int) -> Color? {
        switch code {
        case 200..<300: .green
        case 300..<400: .blue
        case 400..<500: .yellow
        case 500..<600: .red
        default: nil
        }
    }
}

@MainActor
@Observable
final class IDEHTTPSupport {
    /// `client.global.set` values for this window. They are not written to disk.
    let globals = HTTPGlobalStore()
    /// Cookies collected by requests in this window. `@no-cookie-jar` skips it.
    let cookieJar = HTTPCookieJar()
    /// The schemas `###@scheme:` lines name, for GraphQL completion in this window's files.
    let graphQLSchemas = GraphQLSchemaStore()
    /// `http-client.env.json` values for the selected environment.
    let environments = HTTPEnvironmentStore()
    /// Last response of each `# @name` request in this window.
    let namedResponses = HTTPNamedResponseStore()
    private(set) var responseLog = HTTPResponseLog() {
        didSet {
            let hasLines = !responseLog.lines.isEmpty
            if hasResponseLines != hasLines { hasResponseLines = hasLines }
        }
    }
    /// Whether the log has anything to show. The menu bar and the tab strip ask this; reading `responseLog`
    /// there would evaluate them again for every event of a stream.
    private(set) var hasResponseLines = false
    /// Last 20 sends in this window. Restoring one puts it back in the log.
    private(set) var sendHistory: [HTTPSendHistoryEntry] = []
    private(set) var isSending = false
    /// True while a `WEBSOCKET` request is connected. The response header shows a send field.
    private(set) var isWebSocketOpen = false
    private var webSocket: (any HTTPWebSocketTransport)?
    private(set) var showsPrettyBody = true
    private(set) var canTogglePretty = false
    private var lastPrepared: HTTPPreparedRequest?
    private var lastResponse: HTTPURLResponse?
    private var lastResponseData: Data?
    /// The history entry currently shown in the log. Nil while a load run is showing its last body.
    private(set) var displayedHistoryID: UUID?
    /// The file the last send wrote with `>>` or an automatic body save.
    private(set) var lastSavedFile: URL?
    private(set) var showsRepeat = false
    private(set) var repeatLatestLatency: TimeInterval?
    private(set) var repeatAverageLatency: TimeInterval?
    private(set) var showsRunAll = false
    private(set) var runAllPassed = 0
    private(set) var runAllFailed = 0
    private var sendTask: Task<Void, Never>?
    /// The last send, repeat, or benchmark, so the response panel can run it again.
    private var lastRun: LastRun?
    /// The Repeated Requests or Benchmark sheet, presented by the window.
    var loadDraft: IDEHTTPLoadDraft?
    private(set) var showsBenchmark = false
    private(set) var benchmarkChart: [HTTPLoadChartPoint] = []
    private(set) var benchmarkSummary: HTTPLoadSummary?
    private(set) var benchmarkSamples: [HTTPLoadSample] = []
    private(set) var previousBenchmarkChart: [HTTPLoadChartPoint] = []
    private(set) var previousBenchmarkSummary: HTTPLoadSummary?
    enum BenchmarkSaveResult: Equatable {
        case saved(URL)
        case failed(String)
    }

    /// How the last Save JSON or Save CSV went; cleared by the next benchmark.
    private(set) var benchmarkSaveResult: BenchmarkSaveResult?
    private var lastBenchmarkFileURL: URL?
    private(set) var benchmarkCompleted = 0
    private(set) var benchmarkErrors = 0
    private(set) var benchmarkRequestsPerSecond = 0.0

    var canExportBenchmark: Bool {
        benchmarkSummary != nil && !benchmarkSamples.isEmpty
    }

    var canResend: Bool {
        lastRun != nil && !isSending
    }

    /// Help text for the response-panel resend button, matching the last run.
    var resendHelp: String {
        switch lastRun {
        case .repeated: "Repeat Requests Again"
        case .benchmark: "Benchmark Again"
        case .all: "Run All Again"
        case .send, nil: "Send Request Again"
        }
    }

    /// Header metric: requests/sec for a benchmark, latest then average latency for a repeat,
    /// the pass/fail strip for Run All, otherwise the last duration.
    var headerMetricText: String? {
        if showsBenchmark {
            return String(format: "%.1f req/s", benchmarkRequestsPerSecond)
        }
        if showsRunAll {
            return "\(runAllPassed) passed, \(runAllFailed) failed"
        }
        if showsRepeat {
            if isSending, let latest = repeatLatestLatency {
                return String(format: "%.0f ms", latest * 1000)
            }
            if let average = repeatAverageLatency {
                return String(format: "avg %.0f ms", average * 1000)
            }
        }
        guard let duration = lastDuration else { return nil }
        return String(format: "%.0f ms", duration * 1000)
    }

    var canCopyAsCurl: Bool {
        lastPrepared != nil || lastRun != nil
    }

    /// True when a previous history body and the current body can open in the diff viewer.
    var canCompareWithPrevious: Bool {
        comparePair() != nil
    }

    /// True when the last send wrote a file that can be compared with the current body.
    var canCompareWithSavedFile: Bool {
        savedFileComparePair() != nil
    }

    /// Previous history body on the left, current body on the right.
    func comparePair() -> HTTPResponseComparePair? {
        guard let current = currentCompareBody() else { return nil }
        guard let previousIndex = previousHistoryIndex(),
              let previousData = sendHistory[previousIndex].data,
              let previous = HTTPJSONInspect.compareText(previousData) else {
            return nil
        }
        return HTTPResponseComparePair(
            previous: previous,
            current: current,
            previousTitle: "Previous",
            currentTitle: "Current"
        )
    }

    /// The saved file on the left, the current body on the right.
    func savedFileComparePair() -> HTTPResponseComparePair? {
        guard let lastSavedFile,
              let current = HTTPJSONInspect.compareText(lastResponseData),
              let data = try? Data(contentsOf: lastSavedFile),
              let saved = HTTPJSONInspect.compareText(data) else {
            return nil
        }
        return HTTPResponseComparePair(
            previous: saved,
            current: current,
            previousTitle: lastSavedFile.lastPathComponent,
            currentTitle: "Current"
        )
    }

    /// JSON path under a click in the response log.
    func jsonHit(at utf16Offset: Int) -> HTTPJSONHit? {
        HTTPJSONInspect.hit(inLog: responseLog.lines, utf16Offset: utf16Offset)
    }

    private(set) var environmentNames: [String] = []
    private(set) var selectedEnvironmentName: String?

    func setProjectRoot(_ url: URL?) {
        environments.setProjectRoot(url)
        reloadEnvironments(fileURL: nil)
    }

    func selectEnvironment(_ name: String?) {
        environments.select(name)
        selectedEnvironmentName = environments.resolvedName
    }

    func reloadEnvironments(fileURL: URL?) {
        environments.reload(fileURL: fileURL)
        environmentNames = environments.names
        selectedEnvironmentName = environments.resolvedName
    }

    /// File variables still win. Environment values override in-memory globals.
    func substitutionGlobals() -> [String: String] {
        var values = globals.snapshot()
        for (name, value) in environments.selectedValues {
            values[name] = value
        }
        return values
    }

    func resend() {
        guard let lastRun, !isSending else { return }
        switch lastRun {
        case .send(let text, let caretUTF16Offset, let fileURL):
            send(text: text, caretUTF16Offset: caretUTF16Offset, fileURL: fileURL)
        case .repeated(let text, let caretUTF16Offset, let fileURL, let options, let session):
            repeatRequests(
                text: text,
                caretUTF16Offset: caretUTF16Offset,
                fileURL: fileURL,
                options: options,
                session: session
            )
        case .benchmark(let text, let caretUTF16Offset, let fileURL, let options, let session):
            benchmark(
                text: text,
                caretUTF16Offset: caretUTF16Offset,
                fileURL: fileURL,
                options: options,
                session: session
            )
        case .all(let text, let fileURL, let session):
            runAll(text: text, fileURL: fileURL, session: session)
        }
    }

    var lastStatusCode: Int? {
        responseLog.statusCode
    }

    var lastDuration: TimeInterval? {
        responseLog.duration
    }

    func cancel() {
        sendTask?.cancel()
        sendTask = nil
        webSocket?.close()
        webSocket = nil
        isWebSocketOpen = false
        isSending = false
    }

    /// Posts a text frame on the open WebSocket and logs it.
    func sendWebSocketText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isWebSocketOpen, let webSocket, !trimmed.isEmpty else { return }
        Task { @MainActor in
            do {
                try await webSocket.send(.text(trimmed))
                responseLog.appendNote("→ \(trimmed)")
            } catch {
                responseLog.appendError(error.localizedDescription)
            }
        }
    }

    func send(
        text: String,
        caretUTF16Offset: Int,
        fileURL: URL?,
        session: URLSession? = nil,
        webSocket webSocketTransport: (any HTTPWebSocketTransport)? = nil
    ) {
        cancel()
        lastRun = .send(text: text, caretUTF16Offset: caretUTF16Offset, fileURL: fileURL)
        clearBenchmark()
        clearRepeat()
        clearRunAll()
        clearLastResponse()
        reloadEnvironments(fileURL: fileURL)
        responseLog.reset()
        isSending = true

        sendTask = Task { @MainActor in
            let started = Date()
            do {
                let prepared = try HTTPRequestParser.parse(
                    text: text,
                    caretUTF16Offset: caretUTF16Offset,
                    fileURL: fileURL,
                    globals: substitutionGlobals(),
                    namedResponses: namedResponses.snapshot(),
                    historyFolder: HTTPSyntax.historyDirectory()
                )
                lastPrepared = prepared
                responseLog.appendRequest(HTTPClient.formatRequest(prepared))
                if HTTPWebSocket.isWebSocket(prepared) {
                    try await runWebSocket(
                        prepared,
                        session: session,
                        transport: webSocketTransport,
                        started: started
                    )
                    return
                }
                let headersLogged = SSEHeaderFlag()
                let (response, data) = try await HTTPClient.sendLive(
                    prepared,
                    session: session,
                    cookies: prepared.options.useCookieJar ? cookieJar : nil,
                    onHeaders: { response in
                        await MainActor.run {
                            headersLogged.value = true
                            self.responseLog.appendResponse(Self.sseHeaderText(response))
                        }
                    },
                    onEvent: { event in
                        await MainActor.run {
                            self.responseLog.appendNote(event.logText)
                        }
                    }
                )
                rememberResponse(response, data: data)
                HTTPNamedResponses.record(name: prepared.name, response: response, data: data, in: namedResponses)
                if HTTPSSE.isEventStream(response) {
                    if !headersLogged.value {
                        responseLog.appendResponse(HTTPClient.formatResponse(response, data: data, pretty: false))
                    }
                } else {
                    let formatted = HTTPClient.formatResponse(response, data: data, pretty: showsPrettyBody)
                    responseLog.appendResponse(formatted)
                }
                applyBindingsAndOutput(prepared: prepared, response: response, data: data)
                let duration = Date().timeIntervalSince(started)
                responseLog.markFinished(
                    statusCode: response.statusCode,
                    duration: duration
                )
                recordHistory(
                    prepared: prepared,
                    response: response,
                    data: data,
                    duration: duration
                )
            } catch is CancellationError {
                responseLog.appendNote("Stopped")
                responseLog.markFinished(statusCode: lastStatusCode, duration: Date().timeIntervalSince(started))
            } catch let error as HTTPRequestParserError {
                responseLog.appendError(error.localizedDescription)
                responseLog.markFinished(statusCode: nil, duration: Date().timeIntervalSince(started))
            } catch let error as HTTPClientError {
                if Self.isCancellation(error) {
                    responseLog.appendNote("Stopped")
                } else {
                    responseLog.appendError(error.localizedDescription)
                }
                responseLog.markFinished(statusCode: lastStatusCode, duration: Date().timeIntervalSince(started))
            } catch {
                if Self.isCancellation(error) {
                    responseLog.appendNote("Stopped")
                } else {
                    responseLog.appendError(error.localizedDescription)
                }
                responseLog.markFinished(statusCode: lastStatusCode, duration: Date().timeIntervalSince(started))
            }
            isWebSocketOpen = false
            webSocket = nil
            isSending = false
            sendTask = nil
        }
    }

    private func runWebSocket(
        _ prepared: HTTPPreparedRequest,
        session: URLSession?,
        transport: (any HTTPWebSocketTransport)?,
        started: Date
    ) async throws {
        let cookies = prepared.options.useCookieJar ? cookieJar : nil
        let ownsSession = session == nil && transport == nil
        let active = session ?? HTTPWebSocket.makeSession(options: prepared.options, cookies: cookies)
        defer {
            if ownsSession {
                active.finishTasksAndInvalidate()
            }
        }
        let socket = transport ?? URLSessionWebSocketTransport(session: active)
        webSocket = socket
        let handshake = HTTPWebSocket.handshakeRequest(for: prepared, timeout: HTTPClient.requestTimeout)
        try await socket.open(request: handshake)
        isWebSocketOpen = true
        responseLog.appendNote("WebSocket connected")
        if let body = prepared.body, let text = String(data: body, encoding: .utf8), !text.isEmpty {
            try await socket.send(.text(text))
            responseLog.appendNote("→ \(text)")
        }
        do {
            while !Task.isCancelled {
                let frame = try await socket.receive()
                responseLog.appendNote("← \(frame.logText)")
            }
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                responseLog.appendNote("Stopped")
            } else {
                throw error
            }
        }
        socket.close()
        isWebSocketOpen = false
        webSocket = nil
        responseLog.markFinished(statusCode: 101, duration: Date().timeIntervalSince(started))
        isSending = false
        sendTask = nil
    }

    /// Lets the SSE header callback mark that the log already has the status line.
    private final class SSEHeaderFlag: @unchecked Sendable {
        var value = false
    }

    private static func sseHeaderText(_ response: HTTPURLResponse) -> String {
        var lines = ["HTTP/1.1 \(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode))"]
        for (key, value) in response.allHeaderFields.sorted(by: { String(describing: $0.key) < String(describing: $1.key) }) {
            lines.append("\(key): \(value)")
        }
        return lines.joined(separator: "\n")
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let client = error as? HTTPClientError, case .transport(let inner) = client {
            return isCancellation(inner)
        }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// Sends every request in the file, in order. Named responses and `client.global.set`
    /// apply between them. A transport, parse, or assertion failure stops the run; a non-2xx
    /// without a failed assertion is recorded and the next request still goes out.
    func runAll(text: String, fileURL: URL?, session: URLSession? = nil) {
        cancel()
        lastRun = .all(text: text, fileURL: fileURL, session: session)
        clearBenchmark()
        clearRepeat()
        clearRunAll()
        clearLastResponse()
        showsRunAll = true
        reloadEnvironments(fileURL: fileURL)
        responseLog.reset()
        isSending = true
        sendTask = Task { @MainActor in
            let started = Date()
            let locations = HTTPRequestParser.requestLocations(in: text)
            guard !locations.isEmpty else {
                responseLog.appendError("No HTTP request found.")
                responseLog.markFinished(statusCode: nil, duration: Date().timeIntervalSince(started))
                isSending = false
                sendTask = nil
                return
            }
            var lastStatus: Int?
            for (offset, location) in locations.enumerated() {
                if Task.isCancelled {
                    responseLog.appendNote("Stopped")
                    break
                }
                let requestStarted = Date()
                do {
                    let prepared = try HTTPRequestParser.parse(
                        text: text,
                        caretUTF16Offset: location.utf16Range.lowerBound,
                        fileURL: fileURL,
                        globals: substitutionGlobals(),
                        namedResponses: namedResponses.snapshot(),
                        historyFolder: HTTPSyntax.historyDirectory()
                    )
                    lastPrepared = prepared
                    if HTTPWebSocket.isWebSocket(prepared) {
                        throw HTTPRequestParserError.unsupportedFeature("Send a WebSocket request on its own.")
                    }
                    let (response, data) = try await HTTPClient.send(
                        prepared,
                        session: session,
                        cookies: prepared.options.useCookieJar ? cookieJar : nil
                    )
                    rememberResponse(response, data: data)
                    HTTPNamedResponses.record(name: prepared.name, response: response, data: data, in: namedResponses)
                    let assertionsFailed = applyBindingsAndOutput(prepared: prepared, response: response, data: data)
                    let duration = Date().timeIntervalSince(requestStarted)
                    lastStatus = response.statusCode
                    let passed = requestPassed(
                        statusCode: response.statusCode,
                        tests: prepared.tests,
                        assertionsFailed: assertionsFailed
                    )
                    if passed {
                        runAllPassed += 1
                    } else {
                        runAllFailed += 1
                    }
                    responseLog.appendNote(
                        String(
                            format: "#%d  %@  %d  %.0f ms",
                            offset + 1,
                            prepared.method,
                            response.statusCode,
                            duration * 1000
                        )
                    )
                    recordHistory(prepared: prepared, response: response, data: data, duration: duration)
                    if assertionsFailed {
                        responseLog.appendNote(runAllSummary(ran: offset + 1))
                        responseLog.markFinished(statusCode: lastStatus, duration: Date().timeIntervalSince(started))
                        isSending = false
                        sendTask = nil
                        return
                    }
                } catch {
                    runAllFailed += 1
                    responseLog.appendError(error.localizedDescription)
                    responseLog.appendNote(runAllSummary(ran: offset))
                    responseLog.markFinished(statusCode: lastStatus, duration: Date().timeIntervalSince(started))
                    isSending = false
                    sendTask = nil
                    return
                }
            }
            responseLog.appendNote(runAllSummary(ran: locations.count))
            if let lastResponse, let lastResponseData {
                responseLog.appendResponse(
                    HTTPClient.formatResponse(lastResponse, data: lastResponseData, pretty: showsPrettyBody)
                )
            }
            responseLog.markFinished(statusCode: lastStatus, duration: Date().timeIntervalSince(started))
            isSending = false
            sendTask = nil
        }
    }

    func restoreHistory(_ id: UUID) {
        guard let entry = sendHistory.first(where: { $0.id == id }) else { return }
        clearBenchmark()
        clearRepeat()
        clearRunAll()
        responseLog.restore(lines: entry.lines, statusCode: entry.statusCode, duration: entry.duration)
        lastPrepared = entry.prepared
        displayedHistoryID = entry.id
        lastSavedFile = entry.savedFile
        if let response = entry.response, let data = entry.data {
            rememberResponse(response, data: data)
        } else {
            lastResponse = nil
            lastResponseData = nil
            canTogglePretty = false
        }
    }

    func presentLoadSheet(kind: IDEHTTPLoadDraft.Kind, line: Int, fileURL: URL?) {
        loadDraft = IDEHTTPLoadDraft(kind: kind, line: line, fileURL: fileURL)
    }

    func repeatRequests(
        text: String,
        caretUTF16Offset: Int,
        fileURL: URL?,
        options: HTTPRepeatOptions,
        session: URLSession? = nil
    ) {
        cancel()
        lastRun = .repeated(
            text: text,
            caretUTF16Offset: caretUTF16Offset,
            fileURL: fileURL,
            options: options,
            session: session
        )
        clearBenchmark()
        clearRepeat()
        clearRunAll()
        clearLastResponse()
        showsRepeat = true
        reloadEnvironments(fileURL: fileURL)
        responseLog.reset()
        isSending = true
        sendTask = Task { @MainActor in
            let started = Date()
            do {
                let blueprint = try HTTPRequestParser.makeBlueprint(
                    text: text, caretUTF16Offset: caretUTF16Offset, fileURL: fileURL
                )
                let globals = substitutionGlobals()
                let named = namedResponses.snapshot()
                let preview = try blueprint.prepare(globals: globals, namedResponses: named)
                lastPrepared = preview
                responseLog.appendRequest(HTTPClient.formatRequest(preview))
                responseLog.appendNote("Repeating \(options.clamped().count) times")
                let cookies = preview.options.useCookieJar ? cookieJar : nil
                let result = await HTTPLoadRunner.repeatRequests(
                    blueprint: blueprint,
                    options: options,
                    globals: globals,
                    namedResponses: named,
                    cookies: cookies,
                    session: session,
                    onSample: { _, sample in
                        Task { @MainActor in
                            self.repeatLatestLatency = sample.latency
                        }
                    }
                )
                for (offset, sample) in result.samples.enumerated() {
                    responseLog.appendNote(HTTPLoadStats.compactLine(index: offset + 1, sample: sample))
                }
                if !result.samples.isEmpty {
                    let total = result.samples.reduce(0.0) { $0 + $1.latency }
                    repeatAverageLatency = total / Double(result.samples.count)
                    repeatLatestLatency = result.samples.last?.latency
                }
                if let prepared = result.lastPrepared {
                    lastPrepared = prepared
                }
                if let response = result.lastResponse, let data = result.lastData {
                    rememberResponse(response, data: data)
                    HTTPNamedResponses.record(
                        name: result.lastPrepared?.name,
                        response: response,
                        data: data,
                        in: namedResponses
                    )
                    responseLog.appendResponse(HTTPClient.formatResponse(response, data: data, pretty: showsPrettyBody))
                    responseLog.markFinished(
                        statusCode: response.statusCode,
                        duration: Date().timeIntervalSince(started)
                    )
                } else {
                    if result.cancelled {
                        responseLog.appendNote("Stopped")
                    }
                    responseLog.markFinished(statusCode: nil, duration: Date().timeIntervalSince(started))
                }
            } catch {
                responseLog.appendError(error.localizedDescription)
                responseLog.markFinished(statusCode: nil, duration: Date().timeIntervalSince(started))
            }
            isSending = false
            sendTask = nil
        }
    }

    func benchmark(
        text: String,
        caretUTF16Offset: Int,
        fileURL: URL?,
        options: HTTPBenchmarkOptions,
        session: URLSession? = nil
    ) {
        cancel()
        lastRun = .benchmark(
            text: text,
            caretUTF16Offset: caretUTF16Offset,
            fileURL: fileURL,
            options: options,
            session: session
        )
        if let benchmarkSummary {
            previousBenchmarkSummary = benchmarkSummary
            previousBenchmarkChart = benchmarkChart
        }
        clearBenchmark()
        clearRepeat()
        clearRunAll()
        clearLastResponse()
        showsBenchmark = true
        lastBenchmarkFileURL = fileURL
        benchmarkSaveResult = nil
        reloadEnvironments(fileURL: fileURL)
        responseLog.reset()
        isSending = true
        sendTask = Task { @MainActor in
            do {
                let blueprint = try HTTPRequestParser.makeBlueprint(
                    text: text, caretUTF16Offset: caretUTF16Offset, fileURL: fileURL
                )
                let globals = substitutionGlobals()
                let named = namedResponses.snapshot()
                let preview = try blueprint.prepare(globals: globals, namedResponses: named)
                lastPrepared = preview
                let cookies = preview.options.useCookieJar ? cookieJar : nil
                let result = await HTTPLoadRunner.benchmark(
                    blueprint: blueprint,
                    options: options,
                    globals: globals,
                    namedResponses: named,
                    cookies: cookies,
                    session: session,
                    onProgress: { progress in
                        Task { @MainActor in
                            self.benchmarkChart = progress.chart
                            self.benchmarkCompleted = progress.completed
                            self.benchmarkErrors = progress.errors
                            self.benchmarkRequestsPerSecond = progress.requestsPerSecond
                        }
                    }
                )
                benchmarkChart = result.chart
                benchmarkSummary = result.summary
                benchmarkSamples = result.samples
                benchmarkCompleted = result.summary.completed
                benchmarkErrors = result.summary.errors
                benchmarkRequestsPerSecond = result.summary.requestsPerSecond
                responseLog.appendNote(result.summary.text)
                if result.cancelled {
                    responseLog.appendNote("Stopped")
                }
                responseLog.markFinished(
                    statusCode: result.summary.status2xx > 0 ? 200 : nil,
                    duration: result.summary.duration
                )
            } catch {
                showsBenchmark = false
                responseLog.appendError(error.localizedDescription)
                responseLog.markFinished(statusCode: nil, duration: 0)
            }
            isSending = false
            sendTask = nil
        }
    }

    func reportLoadError(_ message: String) {
        clearBenchmark()
        clearRepeat()
        clearRunAll()
        clearLastResponse()
        responseLog.reset()
        responseLog.appendError(message)
        responseLog.markFinished(statusCode: nil, duration: 0)
    }

    func benchmarkMarkdown() -> String? {
        benchmarkSummary.map(HTTPLoadExport.markdown)
    }

    /// Writes the benchmark's samples beside the `.http` file and says where, or why it could not.
    func saveBenchmark(extension ext: String) {
        guard let export = benchmarkExport(extension: ext) else { return }
        do {
            try FileManager.default.createDirectory(
                at: export.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try export.data.write(to: export.url, options: .atomic)
            benchmarkSaveResult = .saved(export.url)
        } catch {
            benchmarkSaveResult = .failed("Could not save \(export.url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    func benchmarkExport(extension ext: String) -> (url: URL, data: Data)? {
        guard canExportBenchmark else { return nil }
        let url = HTTPLoadExport.fileURL(beside: lastBenchmarkFileURL, extension: ext)
        do {
            if ext == "json" {
                return (url, try HTTPLoadExport.json(benchmarkSamples))
            }
            guard let data = HTTPLoadExport.csv(benchmarkSamples).data(using: .utf8) else { return nil }
            return (url, data)
        } catch {
            return nil
        }
    }

    func togglePrettyBody() {
        guard canTogglePretty, let lastResponse, let lastResponseData else { return }
        showsPrettyBody.toggle()
        responseLog.replaceLastResponse(
            HTTPClient.formatResponse(lastResponse, data: lastResponseData, pretty: showsPrettyBody)
        )
    }

    func curlCommand() -> String? {
        if let lastPrepared {
            return HTTPCurlExport.command(for: lastPrepared)
        }
        return preparedFromLastRun().map(HTTPCurlExport.command(for:))
    }

    func curlCommand(text: String, caretUTF16Offset: Int, fileURL: URL?) -> String? {
        reloadEnvironments(fileURL: fileURL)
        guard let prepared = try? HTTPRequestParser.parse(
            text: text,
            caretUTF16Offset: caretUTF16Offset,
            fileURL: fileURL,
            globals: substitutionGlobals(),
            namedResponses: namedResponses.snapshot(),
            historyFolder: HTTPSyntax.historyDirectory()
        ) else { return nil }
        lastPrepared = prepared
        return HTTPCurlExport.command(for: prepared)
    }

    private func preparedFromLastRun() -> HTTPPreparedRequest? {
        guard let lastRun else { return nil }
        let text: String
        let caret: Int
        let fileURL: URL?
        switch lastRun {
        case .send(let runText, let runCaret, let runFile):
            text = runText
            caret = runCaret
            fileURL = runFile
        case .repeated(let runText, let runCaret, let runFile, _, _):
            text = runText
            caret = runCaret
            fileURL = runFile
        case .benchmark(let runText, let runCaret, let runFile, _, _):
            text = runText
            caret = runCaret
            fileURL = runFile
        case .all(let runText, let runFile, _):
            text = runText
            caret = 0
            fileURL = runFile
        }
        reloadEnvironments(fileURL: fileURL)
        return try? HTTPRequestParser.parse(
            text: text,
            caretUTF16Offset: caret,
            fileURL: fileURL,
            globals: substitutionGlobals(),
            namedResponses: namedResponses.snapshot(),
            historyFolder: HTTPSyntax.historyDirectory()
        )
    }

    /// Applies `client.global.set`, then `client.test` / `client.assert`. Returns whether an
    /// assertion failed. Load runs never call this.
    @discardableResult
    private func applyBindingsAndOutput(
        prepared: HTTPPreparedRequest,
        response: HTTPURLResponse,
        data: Data
    ) -> Bool {
        let captured = HTTPResponseCapture.apply(bindings: prepared.bindings, data: data, store: globals)
        for note in captured.notes {
            responseLog.appendNote(note)
        }
        for message in captured.errors {
            responseLog.appendError(message)
        }
        let asserted = HTTPResponseHandlers.evaluate(
            tests: prepared.tests,
            statusCode: response.statusCode,
            data: data
        )
        for note in asserted.notes {
            responseLog.appendNote(note)
        }
        for message in asserted.errors {
            responseLog.appendError(message)
        }
        let output = prepared.output ?? HTTPResponseDownload.output(
            for: response,
            data: data,
            requestURL: prepared.url,
            folder: HTTPSyntax.historyDirectory()
        )
        if let output {
            do {
                let written = try HTTPResponseFiles.write(data, to: output)
                lastSavedFile = written
                responseLog.appendSavedFile(written)
            } catch {
                responseLog.appendError(error.localizedDescription)
            }
        }
        return asserted.failed
    }

    private func requestPassed(statusCode: Int, tests: [HTTPResponseTest], assertionsFailed: Bool) -> Bool {
        if assertionsFailed { return false }
        if !tests.isEmpty { return true }
        return (200..<300).contains(statusCode)
    }

    private func runAllSummary(ran: Int) -> String {
        String(format: "Ran %d requests, %d passed, %d failed", ran, runAllPassed, runAllFailed)
    }

    private func recordHistory(
        prepared: HTTPPreparedRequest,
        response: HTTPURLResponse,
        data: Data,
        duration: TimeInterval
    ) {
        let entry = HTTPSendHistoryEntry(
            id: UUID(),
            date: Date(),
            method: prepared.method,
            url: prepared.url.absoluteString,
            statusCode: response.statusCode,
            duration: duration,
            lines: [
                .request(HTTPClient.formatRequest(prepared)),
                .response(HTTPClient.formatResponse(response, data: data, pretty: showsPrettyBody)),
            ],
            prepared: prepared,
            response: response,
            data: data,
            savedFile: lastSavedFile
        )
        sendHistory.append(entry)
        if sendHistory.count > 20 {
            sendHistory.removeFirst(sendHistory.count - 20)
        }
        displayedHistoryID = entry.id
    }

    private func rememberResponse(_ response: HTTPURLResponse, data: Data) {
        lastResponse = response
        lastResponseData = data
        canTogglePretty = Self.isPrettyJSON(response: response, data: data)
    }

    private func clearLastResponse() {
        lastPrepared = nil
        lastResponse = nil
        lastResponseData = nil
        canTogglePretty = false
        showsPrettyBody = true
        displayedHistoryID = nil
        lastSavedFile = nil
    }

    private func currentCompareBody() -> String? {
        if let displayedHistoryID,
           let entry = sendHistory.first(where: { $0.id == displayedHistoryID }) {
            return HTTPJSONInspect.compareText(entry.data)
        }
        return HTTPJSONInspect.compareText(lastResponseData)
    }

    private func previousHistoryIndex() -> Int? {
        if let displayedHistoryID,
           let index = sendHistory.firstIndex(where: { $0.id == displayedHistoryID }) {
            return index > 0 ? index - 1 : nil
        }
        return sendHistory.indices.last
    }

    private func clearBenchmark() {
        showsBenchmark = false
        benchmarkChart = []
        benchmarkSummary = nil
        benchmarkSamples = []
        benchmarkCompleted = 0
        benchmarkErrors = 0
        benchmarkRequestsPerSecond = 0
    }

    private func clearRepeat() {
        showsRepeat = false
        repeatLatestLatency = nil
        repeatAverageLatency = nil
    }

    private func clearRunAll() {
        showsRunAll = false
        runAllPassed = 0
        runAllFailed = 0
    }

    private static func isPrettyJSON(response: HTTPURLResponse, data: Data) -> Bool {
        guard let contentType = response.value(forHTTPHeaderField: "Content-Type"),
              contentType.lowercased().contains("json"),
              (try? JSONSerialization.jsonObject(with: data)) != nil else {
            return false
        }
        return true
    }

    // MARK: - GraphQL schemas

    /// Starts loading the schema of every `###@scheme:` line in `text`, so the first completion in a
    /// GraphQL body finds it. The store decides which addresses it may fetch on its own.
    func prefetchSchemas(in text: String, fileURL: URL?) {
        guard text.contains("@scheme") else { return }
        let directives = HTTPGraphQLDirective.directives(in: text)
        guard !directives.isEmpty else { return }
        reloadEnvironments(fileURL: fileURL)
        let globals = substitutionGlobals()
        let store = graphQLSchemas
        for directive in directives {
            guard case .success(let request) = GraphQLSchemaResolver.resolve(
                directive, in: text, fileURL: fileURL, globals: globals
            ) else { continue }
            Task { await store.prefetch(request) }
        }
    }

    /// HTTP: Refresh GraphQL Schema. Fetches the schema in effect at the caret now, and reports in the
    /// response log.
    func refreshSchema(text: String, caretUTF16Offset: Int, fileURL: URL?) {
        responseLog.reset()
        guard let directive = HTTPGraphQLDirective.directive(in: text, caretUTF16: caretUTF16Offset) else {
            responseLog.appendError("There is no ###@scheme:<url> line above the caret.")
            responseLog.markFinished(statusCode: nil, duration: 0)
            return
        }
        let request: GraphQLSchemaRequest
        reloadEnvironments(fileURL: fileURL)
        switch GraphQLSchemaResolver.resolve(directive, in: text, fileURL: fileURL, globals: substitutionGlobals()) {
        case .failure(let error):
            responseLog.appendError(error.localizedDescription)
            responseLog.markFinished(statusCode: nil, duration: 0)
            return
        case .success(let resolved):
            request = resolved
        }
        let address = request.url.isFileURL ? request.url.path : request.url.absoluteString
        responseLog.appendNote("Loading GraphQL schema from \(address)")
        let started = Date()
        let store = graphQLSchemas
        Task { @MainActor in
            do {
                let schema = try await store.refresh(request)
                let count = schema.types.values.filter { !$0.name.hasPrefix("__") }.count
                responseLog.appendNote("Loaded \(count) types from \(address)")
            } catch {
                responseLog.appendError("Could not load the schema: \(error.localizedDescription)")
            }
            responseLog.markFinished(statusCode: nil, duration: Date().timeIntervalSince(started))
        }
    }

    private enum LastRun {
        case send(text: String, caretUTF16Offset: Int, fileURL: URL?)
        case repeated(
            text: String,
            caretUTF16Offset: Int,
            fileURL: URL?,
            options: HTTPRepeatOptions,
            session: URLSession?
        )
        case benchmark(
            text: String,
            caretUTF16Offset: Int,
            fileURL: URL?,
            options: HTTPBenchmarkOptions,
            session: URLSession?
        )
        case all(text: String, fileURL: URL?, session: URLSession?)
    }
}
