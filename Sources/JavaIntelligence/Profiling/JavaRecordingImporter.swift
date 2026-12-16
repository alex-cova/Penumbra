import Foundation
import SubprocessKit

/// Why a recording could not be read.
public enum JavaRecordingImportError: Error, Equatable, LocalizedError, Sendable {
    /// No JDK with a `jfr` tool is known.
    case noJFRTool
    /// `jfr` printed an error, which is shown as it came (a corrupt or truncated file).
    case toolFailed(message: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .noJFRTool:
            return "Reading a recording needs the `jfr` tool of a JDK (Java 11 or newer). No installed JDK has one."
        case .toolFailed(let message):
            return message
        case .cancelled:
            return "Reading the recording was cancelled."
        }
    }
}

/// Reads recordings with the JDK's own `jfr print`, as a stream.
public enum JavaRecordingImporter {
    /// What a first, cheap `jfr summary` says: how big the import will be.
    public static func summary(jfr: URL, recording: URL, timeout: Duration = .seconds(60)) async throws -> JFRSummary {
        var request = SubprocessRequest(
            executable: jfr.path, arguments: JavaFlightRecorder.summaryInvocation(jfr: jfr, recording: recording).arguments
        )
        request.timeout = timeout
        let result = try await run(request)
        guard result.exit.succeeded else { throw JavaRecordingImportError.toolFailed(message: firstError(result)) }
        return JFRSummary.parse(result.stdout.text)
    }

    /// Reads the stacks of `recordings` (a Gradle run can write one per JVM) into one profile.
    ///
    /// `stackDepth` is how much of each stack `jfr print` writes, leaf first. It defaults to the most
    /// a recording can hold: a cut stack loses its *root* end, so a Gradle test worker's 200-frame
    /// stacks (`Thread.run` at the bottom) would each become a different tree, and the tree's node
    /// limit would fold a quarter of the samples into `(other)`.
    ///
    /// `progress` gets the number of lines read so far, at most every 20 000 lines, from a
    /// background queue. Cancelling the calling task stops the child process.
    public static func importProfile(
        jfr: URL,
        recordings: [URL],
        events: [String] = JavaFlightRecorder.EventType.profiled,
        stackDepth: Int = JavaFlightRecorder.maximumStackDepth,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> JavaProfile {
        let state = ImportState(wanted: Set(events))
        for recording in recordings {
            try await printRecording(
                jfr: jfr, recording: recording, state: state,
                request: PrintRequest(events: events, stackDepth: stackDepth, progress: progress))
        }
        return state.profile
    }

    /// The heap caps `jfr print` is tried with, in GiB, smallest first; `nil` is the JVM's own
    /// default. `jfr print` keeps a recording's constant pools and every stack in memory, so what it
    /// needs follows the recording (an 89 MB one needs 2.4 GB on JDK 21 and over 3 GB on 25), and
    /// a JVM left to size itself grows into a quarter of the machine. Start small and step up only
    /// when the JVM says it ran out: that happens before the first event, in a few seconds.
    static let heapLadderGiB: [Int?] = [2, 4, 8, nil]

    /// The rungs of ``heapLadderGiB`` a machine with `physicalGiB` of memory can afford (the
    /// uncapped one is always last).
    static func heapRungs(physicalGiB: Int) -> [Int?] {
        heapLadderGiB.filter { rung in rung.map { $0 * 2 <= physicalGiB } ?? true }
    }

    /// Events, stack depth and progress for one `jfr print`, kept together so the call stays small.
    private struct PrintRequest {
        var events: [String]
        var stackDepth: Int
        var progress: (@Sendable (Int) -> Void)?
    }

    private static func printRecording(jfr: URL, recording: URL, state: ImportState, request: PrintRequest) async throws {
        let physicalGiB = Int(ProcessInfo.processInfo.physicalMemory / (1 << 30))
        for cap in heapRungs(physicalGiB: physicalGiB) {
            try Task.checkCancellation()
            let checkpoint = state.checkpoint()
            let call = JavaFlightRecorder.printInvocation(
                jfr: jfr, recording: recording, events: request.events, stackDepth: request.stackDepth, maxHeapGiB: cap
            )
            var subprocess = SubprocessRequest(executable: call.executable.path, arguments: call.arguments)
            subprocess.stdoutCapture = .discard
            subprocess.stderrCapture = .bounded(head: 2_000, tail: 2_000)
            let result = try await run(subprocess) { data in
                state.feed(data, progress: request.progress)
            }
            if result.exit.succeeded {
                state.finishRecording()
                return
            }
            // Out of heap with a cap set: forget what this attempt read and try the next rung.
            if cap != nil, (result.stderr.text + result.stdout.text).contains("OutOfMemoryError") {
                state.restore(checkpoint)
                continue
            }
            throw JavaRecordingImportError.toolFailed(message: firstError(result))
        }
    }

    private static func run(_ request: SubprocessRequest, onChunk: (@Sendable (Data) -> Void)? = nil) async throws -> SubprocessResult {
        do {
            let result = try await SubprocessRunner.run(request, onOutput: onChunk.map { handler in
                { @Sendable data, source in if source == .stdout { handler(data) } }
            })
            if result.cancelled { throw JavaRecordingImportError.cancelled }
            if result.timedOut { throw JavaRecordingImportError.toolFailed(message: "Reading the recording took too long.") }
            return result
        } catch let error as JavaRecordingImportError {
            throw error
        } catch is CancellationError {
            throw JavaRecordingImportError.cancelled
        } catch {
            throw JavaRecordingImportError.toolFailed(message: error.localizedDescription)
        }
    }

    private static func firstError(_ result: SubprocessResult) -> String {
        let text = result.stderr.text + "\n" + result.stdout.text
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "jfr exited with status \(result.exit.status)."
    }

    /// The parser and the profile behind one lock: output arrives on the runner's queue.
    private final class ImportState: @unchecked Sendable {
        private let lock = NSLock()
        private var parser: JFRTextParser
        private var profile_: JavaProfile
        private var lastReported = 0

        init(wanted: Set<String>) {
            let symbols = JavaProfileSymbols()
            parser = JFRTextParser(symbols: symbols, wantedEvents: wanted)
            profile_ = JavaProfile(symbols: symbols)
        }

        var profile: JavaProfile { lock.withLock { profile_ } }

        /// What has been read so far, to go back to when an attempt at a recording is abandoned.
        struct Checkpoint {
            fileprivate var parser: JFRTextParser
            fileprivate var profile: JavaProfile
        }

        func checkpoint() -> Checkpoint { lock.withLock { Checkpoint(parser: parser, profile: profile_) } }

        func restore(_ checkpoint: Checkpoint) {
            lock.withLock {
                parser = checkpoint.parser
                profile_ = checkpoint.profile
                lastReported = 0
            }
        }

        func feed(_ data: Data, progress: (@Sendable (Int) -> Void)?) {
            let lines: Int? = lock.withLock {
                parser.feed(data) { [self] event in profile_.ingest(event) }
                guard parser.linesRead - lastReported >= 20_000 else {
                    return nil
                }
                lastReported = parser.linesRead
                return parser.linesRead
            }
            if let lines { progress?(lines) }
        }

        func finishRecording() {
            lock.withLock {
                parser.finish { [self] event in profile_.ingest(event) }
            }
        }
    }
}
