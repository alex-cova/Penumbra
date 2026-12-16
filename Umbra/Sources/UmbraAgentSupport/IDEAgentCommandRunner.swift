import Darwin
import Foundation
import SubprocessKit

/// A shell command for the agent: run with `/bin/zsh -c` (not a login shell) in the project, with
/// stdin closed and a built environment rather than the app's own.
nonisolated public struct AgentCommandSpec: Sendable {
    public var command: String
    public var workingDirectory: URL
    public var environment: [String: String]
    /// `.infinity` for none: only a command the user chose to leave running.
    public var timeout: TimeInterval
    /// A Seatbelt profile for `/usr/bin/sandbox-exec -p`. `nil` runs the command directly.
    public var sandboxProfile: String?

    public init(
        command: String, workingDirectory: URL, environment: [String: String],
        timeout: TimeInterval, sandboxProfile: String? = nil
    ) {
        self.command = command
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.timeout = timeout
        self.sandboxProfile = sandboxProfile
    }

    /// The process to spawn: `/bin/zsh -c`, wrapped in `sandbox-exec -p` when a profile is set.
    /// SubprocessKit stays generic; the sandbox is just argv.
    public func request() -> SubprocessRequest {
        if let sandboxProfile {
            return SubprocessRequest(
                executable: IDEAgentSandbox.executable,
                arguments: ["-p", sandboxProfile, "/bin/zsh", "-c", command])
        }
        return SubprocessRequest(executable: "/bin/zsh", arguments: ["-c", command])
    }
}

nonisolated public struct AgentCommandResult: Sendable, Equatable {
    /// `nil` when the process was killed by a signal.
    public var exitCode: Int32?
    public var signal: Int32?
    /// stdout and stderr interleaved as they arrived; the middle is dropped past the cap.
    public var output: String
    public var omittedBytes: Int
    public var timedOut: Bool
    public var cancelled: Bool
    public var duration: TimeInterval

    public init(
        exitCode: Int32? = nil, signal: Int32? = nil, output: String = "",
        omittedBytes: Int = 0, timedOut: Bool = false, cancelled: Bool = false,
        duration: TimeInterval = 0
    ) {
        self.exitCode = exitCode
        self.signal = signal
        self.output = output
        self.omittedBytes = omittedBytes
        self.timedOut = timedOut
        self.cancelled = cancelled
        self.duration = duration
    }
}

nonisolated public enum AgentCommandError: Error, LocalizedError, Equatable {
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let detail):
            "The command could not be started: \(detail)"
        }
    }
}

/// What a command's environment holds. Built, not inherited: the app's own environment can carry
/// credentials the user never meant a model-driven command to see.
nonisolated public enum AgentCommandEnvironment {
    public static let basePath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]

    /// - Parameter loginPath: the entries of the user's login-shell `PATH` (`IDELoginShellPath`), which
    ///   go after the JDK and before the system directories, so `gradle` from sdkman is found.
    public static func make(
        javaHome: URL?,
        loginPath: [String] = [],
        extras: [String: String] = [:],
        home: String = NSHomeDirectory(),
        temporaryDirectory: String = NSTemporaryDirectory()
    ) -> [String: String] {
        var path: [String] = []
        if let javaHome { path.append(javaHome.appendingPathComponent("bin").path) }
        var seen = Set<String>()
        path = (path + loginPath + basePath).filter { seen.insert($0).inserted }
        var environment: [String: String] = [
            "PATH": path.joined(separator: ":"),
            "HOME": home,
            // Claude Code treats a missing USER as logged out, even when its credential
            // store is already present under HOME. This is the account name, not a secret.
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": temporaryDirectory,
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1"
        ]
        if let javaHome { environment["JAVA_HOME"] = javaHome.path }
        // Extras win, except that PATH entries are added in front rather than replacing the base.
        for (key, value) in extras {
            environment[key] = key == "PATH" ? value + ":" + (environment["PATH"] ?? "") : value
        }
        return environment
    }
}

/// Runs a command in its own process group, so a timeout or Stop ends its children too (killing
/// only the shell leaves them running), and nothing it started outlives it. The spawning, the
/// bounded capture and the kill live in SubprocessKit; this is the agent's policy on top.
nonisolated public enum AgentCommandRunner {
    /// Keep the start and the end of the output. A build's verdict is at the bottom, so the tail
    /// gets the larger share.
    public static let outputCapture = OutputCapture.bounded(head: 64 * 1_024, tail: 192 * 1_024)

    public static func run(_ spec: AgentCommandSpec, onOutput: @escaping @Sendable (String) -> Void) async throws -> AgentCommandResult {
        var request = spec.request()
        request.workingDirectory = spec.workingDirectory
        request.environment = spec.environment
        request.output = .merged
        request.stdoutCapture = outputCapture
        request.processGroup = true
        request.killGroupOnExit = true
        request.timeout = spec.timeout.isFinite ? .seconds(spec.timeout) : nil
        request.terminationGrace = .seconds(2)

        let decoder = ChunkTextDecoder()
        let result: SubprocessResult
        do {
            result = try await SubprocessRunner.run(request) { data, _ in
                let text = decoder.feed(data)
                if !text.isEmpty { onOutput(text) }
            }
        } catch let error as SubprocessError {
            switch error {
            case .launchFailed(let code), .pipeFailed(let code):
                throw AgentCommandError.launchFailed(String(cString: strerror(code)))
            }
        }
        let rest = decoder.finish()
        if !rest.isEmpty { onOutput(rest) }

        return AgentCommandResult(
            exitCode: result.exit.exitCode, signal: result.exit.signal,
            output: result.stdout.text, omittedBytes: result.stdout.omittedBytes,
            timedOut: result.timedOut, cancelled: result.cancelled, duration: result.duration)
    }
}

/// `UTF8ChunkDecoder` for a `@Sendable` callback. SubprocessKit calls the output handler one chunk
/// at a time on a single queue, so the lock only makes the hand-over to the caller's thread safe.
nonisolated private final class ChunkTextDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder = UTF8ChunkDecoder()

    func feed(_ data: Data) -> String { lock.withLock { decoder.feed(data) } }
    func finish() -> String { lock.withLock { decoder.finish() } }
}
