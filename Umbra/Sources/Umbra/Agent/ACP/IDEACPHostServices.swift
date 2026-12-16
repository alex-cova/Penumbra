import AgentKit
import Foundation

/// Umbra's `ACPHostServices`: `fs/*` through `IDEAgentWorkspace` (unsaved buffers, `PathJail`,
/// checkpoint recording in `ACPClientSession`), `terminal/*` through `AgentCommandRunner`.
/// Capabilities are advertised strictly from what is provided here (plan step 4/5).
enum IDEACPHostServices {
    static func make(
        workspace: IDEAgentWorkspace, root: URL, environment: [String: String] = [:], jobs: IDEAgentJobs? = nil
    ) -> ACPHostServices {
        let terminals = IDEACPTerminalStore(root: root, workspace: workspace, environment: environment, jobs: jobs)
        return ACPHostServices(
            readTextFile: { request in
                try await workspace.readText(path: relativePath(request.path, workspace: workspace))
            },
            writeTextFile: { request in
                let relative = try relativePath(request.path, workspace: workspace)
                try workspace.checkWritable(path: relative)
                if let current = try? await workspace.readText(path: relative) {
                    let whole = AgentTextEdit(
                        location: 0, length: (current as NSString).length, replacement: request.content)
                    try await workspace.replaceText(path: relative, expecting: current, edits: [whole])
                } else {
                    try await workspace.createFile(path: relative, contents: request.content)
                }
            },
            createTerminal: { request in
                try await terminals.create(request)
            },
            terminalOutput: { terminalId in
                await terminals.output(terminalId)
            },
            waitForTerminalExit: { terminalId in
                await terminals.waitForExit(terminalId)
            },
            killTerminal: { terminalId in
                await terminals.kill(terminalId)
            },
            releaseTerminal: { terminalId in
                await terminals.release(terminalId)
            })
    }

    /// ACP paths are absolute; the workspace speaks project-relative. The jail resolves (and
    /// refuses) outside paths.
    static func relativePath(_ path: String, workspace: IDEAgentWorkspace) throws -> String {
        let url = try workspace.disk.jail.resolve(path)
        return workspace.disk.jail.relativePath(of: url)
    }
}

/// Terminals an ACP agent created, keyed by the id handed back in `terminal/create`.
final class IDEACPTerminalStore: @unchecked Sendable {
    private struct Entry {
        let byteLimit: Int
        var output = ""
        var exitCode: Int32?
        var signal: Int32?
        var truncated = false
        var finished = false
        var task: Task<Void, Never>?

        mutating func append(_ text: String) {
            let combined = output + text
            let bytes = combined.utf8
            guard bytes.count > byteLimit else {
                output = combined
                return
            }
            truncated = true
            let suffix = bytes.suffix(byteLimit).drop { $0 & 0b1100_0000 == 0b1000_0000 }
            output = String(bytes: suffix, encoding: .utf8) ?? ""
        }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let root: URL
    private let workspace: IDEAgentWorkspace
    /// The agent process environment. Terminals do not inherit the editor's full environment.
    private let environment: [String: String]
    /// The chat's jobs, where its terminals are listed and can be stopped.
    private let jobs: IDEAgentJobs?

    init(root: URL, workspace: IDEAgentWorkspace, environment: [String: String], jobs: IDEAgentJobs? = nil) {
        self.root = root
        self.workspace = workspace
        self.environment = environment
        self.jobs = jobs
    }

    func create(_ request: ACPCreateTerminalRequest) async throws -> String {
        let id = UUID().uuidString
        let commandLine = request.commandLine
        // The same jail as file tools. A cwd outside the project is refused.
        let cwd = try request.cwd.map { try workspace.disk.jail.resolve($0) } ?? root
        var commandEnvironment = environment
        for variable in request.env { commandEnvironment[variable.name] = variable.value }
        let byteLimit = min(max(request.outputByteLimit ?? 256 * 1_024, 0), 256 * 1_024)
        lock.withLock { entries[id] = Entry(byteLimit: byteLimit) }
        var job = IDEAgentJob(origin: .terminal, command: commandLine, directory: cwd.path)
        job.sessionID = request.sessionId
        job.terminalID = id
        job.environment = Dictionary(request.env.map { ($0.name, $0.value) }) { $1 }
        let started = job
        let task = Task { [weak self] in
            guard let self else {
                return
            }
            do {
                let spec = AgentCommandSpec(
                    command: commandLine, workingDirectory: cwd, environment: commandEnvironment,
                    timeout: IDEAgentJobs.timeout)
                let onOutput: @Sendable (String) -> Void = { [weak self] chunk in
                    self?.lock.withLock { self?.entries[id]?.append(chunk) }
                }
                let result = if let jobs {
                    try await jobs.run(spec, as: started, onOutput: onOutput)
                } else {
                    try await AgentCommandRunner.run(spec, onOutput: onOutput)
                }
                lock.withLock {
                    // The streamed tail already respects the terminal's byte limit.
                    entries[id]?.exitCode = result.exitCode
                    entries[id]?.signal = result.signal
                    entries[id]?.finished = true
                }
            } catch {
                lock.withLock {
                    entries[id]?.append(error.localizedDescription)
                    entries[id]?.exitCode = 1
                    entries[id]?.finished = true
                }
            }
        }
        lock.withLock { entries[id]?.task = task }
        return id
    }

    func output(_ id: String) async -> ACPTerminalOutput {
        lock.withLock {
            guard let entry = entries[id] else {
                return ACPTerminalOutput(output: "")
            }
            return ACPTerminalOutput(output: entry.output, truncated: entry.truncated,
                                     exitCode: entry.finished ? entry.exitCode.map(Int.init) : nil,
                                     signal: entry.finished ? entry.signal.map(String.init) : nil)
        }
    }

    func waitForExit(_ id: String) async -> ACPTerminalOutput {
        while !Task.isCancelled {
            let done: Bool = lock.withLock { entries[id]?.finished ?? true }
            if done {
                return await output(id)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await output(id)
    }

    func kill(_ id: String) async {
        lock.withLock { entries[id]?.task }?.cancel()
    }

    func release(_ id: String) async {
        let task: Task<Void, Never>? = lock.withLock { entries.removeValue(forKey: id)?.task }
        task?.cancel()
    }
}
