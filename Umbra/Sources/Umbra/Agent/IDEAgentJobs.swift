import Foundation
import Observation
import UmbraAgentSupport

/// The end of a command's output, kept apart from any card. Appended to by the process's reader on any
/// thread, and bounded however much the command prints.
nonisolated final class IDEAgentJobOutput: @unchecked Sendable {
    static let limit = 64 * 1_024
    private static let droppedNote = "[Earlier output is not kept.]\n"

    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var dropped = false

    init(_ text: String = "") {
        if !text.isEmpty { append(text) }
    }

    func append(_ text: String) {
        lock.withLock {
            bytes.append(contentsOf: text.utf8)
            // Cut only at twice the limit, so a chatty command does not move the buffer on every chunk.
            guard bytes.count > 2 * Self.limit else {
                return
            }
            bytes.removeFirst(bytes.count - Self.limit)
            dropped = true
        }
    }

    var text: String {
        lock.withLock {
            let cut = dropped || bytes.count > Self.limit
            let tail = bytes.suffix(Self.limit).drop { cut && $0 & 0b1100_0000 == 0b1000_0000 }
            return (cut ? Self.droppedNote : "") + (String(bytes: tail, encoding: .utf8) ?? "")
        }
    }
}

/// One command Umbra started for a chat. Its process outlives the card that shows it, and the turn.
nonisolated struct IDEAgentJob: Identifiable, Sendable {
    enum Origin: String, Codable, Sendable {
        /// `!command`, or Run Again.
        case you
        /// Umbra Native's `run_command`.
        case agent
        /// A terminal an external agent asked for.
        case terminal
    }

    enum Ending: Equatable, Sendable, Codable {
        case exited(Int32)
        case signalled(Int32)
        case stopped
        case timedOut
        case failed(String)
        /// Umbra closed while it ran, so nothing is known about how, or whether, it ended.
        case unknown

        init(_ result: AgentCommandResult) {
            if result.cancelled {
                self = .stopped
            } else if result.timedOut {
                self = .timedOut
            } else if let code = result.exitCode {
                self = .exited(code)
            } else {
                self = .signalled(result.signal ?? 0)
            }
        }
    }

    var id = UUID()
    var origin: Origin
    var command: String
    var directory: String
    /// The tool call that shows it, when one does.
    var callID: String?
    /// The external session that asked for it, and the terminal it knows it by.
    var sessionID: String?
    var terminalID: String?
    /// The message of the turn it started in.
    var prompt = ""
    var startedAt = Date()
    var endedAt: Date?
    var ending: Ending?
    var output = IDEAgentJobOutput()
    /// What it needs to run again as it ran. Never saved: an agent's variables can hold secrets.
    var environment: [String: String] = [:]
    var sandboxProfile: String?
    /// Why it cannot be run again, when it cannot.
    var cannotRerun: String?

    var isRunning: Bool { ending == nil }

    var isError: Bool {
        switch ending {
        case nil, .exited(0), .stopped:
            false
        default:
            true
        }
    }

    var stateText: String {
        switch ending {
        case nil:
            "Running"
        case .exited(let code):
            code == 0 ? "Finished" : "Exited with code \(code)"
        case .signalled(let signal):
            "Ended by signal \(signal)"
        case .stopped:
            "Stopped"
        case .timedOut:
            "Stopped at its time limit"
        case .failed(let reason):
            "Could not run: \(reason)"
        case .unknown:
            "Unknown: Umbra closed while it was running"
        }
    }

    var originText: String {
        switch origin {
        case .you:
            "You ran this"
        case .agent:
            "Agent command"
        case .terminal:
            "Agent terminal"
        }
    }
}

/// A job as it is saved: the end of its output, never what was added to its environment.
nonisolated struct IDEAgentPersistedJob: Codable, Sendable {
    static let outputLimit = 4_000

    var id: UUID
    var origin: IDEAgentJob.Origin
    var command: String
    var directory: String
    var callID: String?
    var sessionID: String?
    var prompt: String
    var startedAt: Date
    var endedAt: Date?
    var ending: IDEAgentJob.Ending?
    var output: String
    // legacy absent key
    // swiftlint:disable:next discouraged_optional_boolean
    var needsLostSettings: Bool?

    init(_ job: IDEAgentJob) {
        id = job.id
        origin = job.origin
        command = job.command
        directory = job.directory
        callID = job.callID
        sessionID = job.sessionID
        prompt = String(job.prompt.prefix(200))
        startedAt = job.startedAt
        endedAt = job.endedAt
        ending = job.ending
        output = String(job.output.text.suffix(Self.outputLimit))
        needsLostSettings = !job.environment.isEmpty || job.sandboxProfile != nil || job.cannotRerun != nil ? true : nil
    }

    /// Read back with no process behind it: one that was running can no longer be told apart from any other.
    var job: IDEAgentJob {
        var job = IDEAgentJob(
            id: id, origin: origin, command: command, directory: directory, callID: callID, sessionID: sessionID,
            prompt: prompt, startedAt: startedAt, endedAt: endedAt, ending: ending ?? .unknown)
        job.output = IDEAgentJobOutput(output)
        if needsLostSettings == true {
            job.cannotRerun = "It ran with settings that are not kept after a restart."
        }
        return job
    }
}

/// A chat's jobs. Switching chats, a turn ending or a card going away changes nothing here; only the
/// process ending, `stop(_:)` or the chat closing does.
@MainActor
@Observable
final class IDEAgentJobs {
    static let limit = 50
    static let savedLimit = 30
    /// The limit on a terminal an agent leaves running. A command of the user's own left in the
    /// background has none.
    nonisolated static let timeout: TimeInterval = 3_600

    private(set) var all: [IDEAgentJob] = []
    /// Goes up when every job is stopped, so work already on its way to starting one gives up.
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var stops: [UUID: @Sendable () -> Void] = [:]
    /// A job started or ended.
    @ObservationIgnored var onChange: () -> Void = {}
    /// The message of the turn in progress, recorded on a job that starts during it.
    @ObservationIgnored var currentPrompt: () -> String = { "" }

    var running: [IDEAgentJob] { all.filter(\.isRunning) }
    var hasRunning: Bool { all.contains(where: \.isRunning) }

    subscript(id: UUID) -> IDEAgentJob? { all.first { $0.id == id } }

    /// Runs a command as a job. Cancelling the caller ends it, and so does `stop(_:)`, which leaves the
    /// caller going to hear how it ended.
    @discardableResult
    func run(
        _ spec: AgentCommandSpec, as job: IDEAgentJob,
        onOutput: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> AgentCommandResult {
        var job = job
        job.sandboxProfile = spec.sandboxProfile
        if job.prompt.isEmpty { job.prompt = currentPrompt() }
        let output = job.output
        let task = Task.detached {
            try await AgentCommandRunner.run(spec) { chunk in
                output.append(chunk)
                onOutput(chunk)
            }
        }
        let id = job.id
        all.append(job)
        stops[id] = { task.cancel() }
        trim()
        onChange()
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            finish(id, .init(result))
            return result
        } catch {
            if error is CancellationError {
                finish(id, .stopped)
            } else {
                output.append(error.localizedDescription + "\n")
                finish(id, .failed(error.localizedDescription))
            }
            throw error
        }
    }

    private func finish(_ id: UUID, _ ending: IDEAgentJob.Ending) {
        stops[id] = nil
        guard let index = all.firstIndex(where: { $0.id == id }), all[index].isRunning else {
            return
        }
        all[index].ending = ending
        all[index].endedAt = Date()
        onChange()
    }

    /// Ends one job's process and everything it started, and no other.
    func stop(_ id: UUID) {
        stops[id]?()
    }

    func stopAll() {
        generation += 1
        for stop in stops.values { stop() }
    }

    /// Ties external terminals to the calls that show them.
    func link(_ callsByTerminal: [String: String]) {
        for index in all.indices {
            guard all[index].callID == nil, let terminal = all[index].terminalID, let call = callsByTerminal[terminal]
            else { continue }
            all[index].callID = call
            onChange()
        }
    }

    /// Forgets every job, stopping what still runs.
    func reset(to saved: [IDEAgentPersistedJob] = []) {
        stopAll()
        stops = [:]
        all = saved.map(\.job)
    }

    var saved: [IDEAgentPersistedJob] { all.suffix(Self.savedLimit).map(IDEAgentPersistedJob.init) }

    /// Running jobs are never dropped: there would be no way left to stop them.
    private func trim() {
        while all.count > Self.limit, let oldest = all.firstIndex(where: { !$0.isRunning }) {
            all.remove(at: oldest)
        }
    }
}
