import Foundation
import SubprocessKit
@testable import Umbra

/// An end-to-end probe of `lldb-dap` over ``DAPClient``, run only by tests.
///
/// The adapter is launched through SubprocessKit. The probe compiles a tiny program, sets one
/// breakpoint, continues to the stop, reads a frame and a variable, steps, and evaluates an
/// expression.
enum LLDBDAPSpike {
    struct Report: Sendable {
        var adapterPath: String
        var adapterVersion: String
        var launched = false
        var stopped = false
        var stopReason: String?
        var frameName: String?
        var variableName: String?
        var variableValue: String?
        var stepped = false
        var evaluated: String?
        var failure: String?

        var summary: String {
            [
                "adapter: \(adapterPath)",
                "version: \(adapterVersion)",
                "launched: \(launched)",
                "stopped: \(stopped) \(stopReason ?? "")",
                "frame: \(frameName ?? "")",
                "variable: \(variableName ?? "") = \(variableValue ?? "")",
                "stepped: \(stepped)",
                "evaluated: \(evaluated ?? "")",
                failure.map { "failure: \($0)" } ?? ""
            ].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    /// Runs the probe. A missing compiler or a protocol failure is recorded on the report.
    static func run(adapterPath: String) async -> Report {
        var report = Report(adapterPath: adapterPath, adapterVersion: await version(of: adapterPath))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-lldb-dap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let sourceURL = root.appendingPathComponent("main.swift")
            try Data(programSource.utf8).write(to: sourceURL)
            let binary = root.appendingPathComponent("spike")
            try await compile(source: sourceURL, binary: binary)
            let session = try DAPClient.make(adapterPath: adapterPath, workingDirectory: root)
            defer { session.stop() }
            try await session.initialize()
            let stopped = try await session.runUntilStop(
                program: binary, cwd: root, file: sourceURL, line: breakpointLine
            )
            report.launched = true
            report.stopped = true
            report.stopReason = stopped.reason
            guard let threadID = stopped.threadID else {
                report.failure = "stopped without a thread id"
                return report
            }
            let frame = try await session.topFrame(threadID: threadID)
            report.frameName = frame.name
            if let value = try await session.variable(named: "value", frameID: frame.id) {
                report.variableName = "value"
                report.variableValue = value
            } else {
                report.failure = "no variable named value in frame \(frame.id)"
                return report
            }
            try await session.stepOver(threadID: threadID)
            report.stepped = true
            let stepped = try await session.topFrame(threadID: threadID)
            report.evaluated = try await session.evaluate("answer", frameID: stepped.id)
            try await session.disconnect()
        } catch {
            report.failure = String(describing: error)
        }
        return report
    }

    /// Line 2 is `let answer`, so a stop there has already executed `let value = 21`.
    private static let breakpointLine = 2
    private static let programSource = """
    let value = 21
    let answer = value + 21
    print(answer)
    """

    private static func version(of path: String) async -> String {
        var request = SubprocessRequest(executable: path, arguments: ["--version"])
        request.stdoutCapture = .bounded(head: 4_096, tail: 0)
        request.stderrCapture = .bounded(head: 1_024, tail: 0)
        request.timeout = .seconds(10)
        guard let result = try? await SubprocessRunner.run(request) else { return "" }
        let text = result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? result.stderr.text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }

    /// Compiles `source` with debug info. Tests use this so they do not link SubprocessKit themselves.
    static func compileExecutable(source: URL, binary: URL) async throws {
        try await compile(source: source, binary: binary)
    }

    /// `xcrun --sdk macosx` selects the SDK. A bare `swiftc` path misses it and cannot load the stdlib.
    private static func compile(source: URL, binary: URL) async throws {
        var request = SubprocessRequest(
            executable: "/usr/bin/xcrun",
            arguments: ["--sdk", "macosx", "swiftc", "-g", "-Onone", "-o", binary.path, source.path]
        )
        request.stdoutCapture = .bounded(head: 8_000, tail: 2_000)
        request.stderrCapture = .bounded(head: 8_000, tail: 4_000)
        request.timeout = .seconds(60)
        let result = try await SubprocessRunner.run(request)
        guard result.exit.succeeded else {
            throw DAPClientError.failed("swiftc failed: \(result.stderr.text)")
        }
    }
}

// The steps only the probe takes; a debug session drives the client through `DAPDebugSession`.
extension DAPClient {
    /// LLVM 21's lldb-dap answers `initialize` and sends `initialized` only after `launch`.
    /// `configurationDone` before `launch` fails. The process is stopped on entry (a `SIGSTOP`
    /// reported as `exception`) so the breakpoint is bound before `continue`; a three-line
    /// program otherwise runs to exit while Swift modules are still loading.
    fileprivate func runUntilStop(program: URL, cwd: URL, file: URL, line: Int) async throws -> Stop {
        let launchSeq = send(command: "launch", arguments: [
            "program": program.path,
            "cwd": cwd.path,
            "stopOnEntry": true,
            "args": [String]()
        ])
        _ = try await event("initialized", seconds: 10)
        let breakpoints = try await request("setBreakpoints", [
            "source": ["path": file.path],
            "breakpoints": [["line": line]]
        ], seconds: 10)
        let verified = (breakpoints.body?.array("breakpoints") ?? []).contains { $0.bool("verified") == true }
        guard verified else { throw DAPClientError.failed("the breakpoint on line \(line) was not verified") }
        let doneSeq = send(command: "configurationDone", arguments: [:])
        let entry = try await event("stopped", seconds: 15)
        _ = try await finish(doneSeq, command: "configurationDone", seconds: 10)
        _ = try await finish(launchSeq, command: "launch", seconds: 5)
        guard let threadID = entry.body?.int("threadId") else {
            throw DAPClientError.failed("entry stop had no thread id. \(debugDump())")
        }
        let continueSeq = send(command: "continue", arguments: ["threadId": threadID])
        let stopped = try await event("stopped", seconds: 20)
        _ = try await finish(continueSeq, command: "continue", seconds: 10)
        return Stop(reason: stopped.body?.string("reason"), threadID: stopped.body?.int("threadId"))
    }

    fileprivate func topFrame(threadID: Int) async throws -> Frame {
        let response = try await request("stackTrace", [
            "threadId": threadID,
            "startFrame": 0,
            "levels": 20
        ], seconds: 20)
        guard let frame = response.body?.array("stackFrames")?.first, let id = frame.int("id") else {
            throw DAPClientError.failed("stackTrace returned no frame id")
        }
        return Frame(id: id, name: frame.string("name") ?? "")
    }

    func variable(named name: String, frameID: Int) async throws -> String? {
        let scopes = try await request("scopes", ["frameId": frameID], seconds: 20)
        for scope in scopes.body?.array("scopes") ?? [] {
            guard let reference = scope.int("variablesReference"), reference > 0 else { continue }
            let variables = try await request("variables", ["variablesReference": reference], seconds: 20)
            for variable in variables.body?.array("variables") ?? [] {
                if variable.string("name") == name { return variable.string("value") }
            }
        }
        return nil
    }

    func stepOver(threadID: Int) async throws {
        async let stepped: DAPValue = request("next", ["threadId": threadID], seconds: 30)
        _ = try await event("stopped", seconds: 30)
        _ = try await stepped
    }

    func evaluate(_ expression: String, frameID: Int) async throws -> String {
        let response = try await request("evaluate", [
            "expression": expression,
            "frameId": frameID,
            "context": "repl"
        ], seconds: 20)
        return response.body?.string("result") ?? ""
    }

    func disconnect() async throws {
        _ = try await request("disconnect", ["terminateDebuggee": true], seconds: 10)
    }
}

private struct Stop: Sendable {
    var reason: String?
    var threadID: Int?
}

private struct Frame: Sendable {
    var id: Int
    var name: String
}
