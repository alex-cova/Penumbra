import Foundation
import XCTest
@testable import Umbra

/// The product path of the lldb-dap spike: breakpoint, variables, step and evaluate through
/// `DAPDebugSession`. Gated on `UMBRA_LLDB_DAP=1` and skipped when `lldb-dap` is absent.
@MainActor
final class DAPDebugSessionTests: XCTestCase {
    func testStopDuringAdapterHandshakeReleasesLaunchAndKeepsTheStoppedState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = root.appendingPathComponent("silent-adapter")
        try "#!/bin/sh\nexec /bin/cat >/dev/null\n".write(to: adapter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let session = DAPDebugSession()
        let launch = Task {
            await session.launch(adapterPath: adapter.path, program: root.appendingPathComponent("unused"),
                                 workingDirectory: root, lineBreakpoints: [:])
        }
        defer { session.stop() }
        for _ in 0..<100 {
            if case .launching = session.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.state, .launching)
        let stoppedAt = ContinuousClock.now
        session.stop()
        await launch.value
        XCTAssertEqual(session.state, .terminated)
        XCTAssertLessThan(stoppedAt.duration(to: .now), .seconds(3))
    }

    func testBreakpointStopVariablesStepAndEvaluate() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP"] == "1" else {
            throw XCTSkip("Set UMBRA_LLDB_DAP=1 to run the lldb-dap session")
        }
        let userPath = ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
        guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
            throw XCTSkip("lldb-dap was not found")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("main.swift")
        try """
        @inline(never)
        func twice(_ input: Int) -> Int {
            let result = input * 2
            return result
        }
        let value = 21
        let answer = value + 21
        print(twice(answer))
        print("done")
        """.write(to: source, atomically: true, encoding: .utf8)
        let binary = root.appendingPathComponent("spike")
        try await LLDBDAPSpike.compileExecutable(source: source, binary: binary)

        let session = DAPDebugSession()
        await session.launch(
            adapterPath: adapter, program: binary, workingDirectory: root,
            lineBreakpoints: [source.path: [7]]
        )
        defer { session.stop() }
        try await waitUntil(session, "the initial breakpoint") { $0.frames.first?.line == 7 }
        let value = session.variables.first { $0.name == "value" }?.value
        XCTAssertTrue(value?.contains("21") == true, session.failureSummary)
        session.stepOver()
        try await waitUntil(session, "the call line after Step Over") { $0.frames.first?.line == 8 }
        let evaluated = await session.evaluate("answer")
        XCTAssertTrue(evaluated?.contains("42") == true, session.failureSummary)

        let caller = try XCTUnwrap(session.frames.first?.name)
        session.stepInto()
        try await waitUntil(session, "Step Into to stop inside twice") {
            $0.frames.first?.name.contains("twice") == true
        }
        XCTAssertEqual(session.frames.dropFirst().first?.name, caller, session.failureSummary)
        let input = await session.evaluate("input")
        XCTAssertTrue(input?.contains("42") == true, session.failureSummary)

        session.stepOut()
        try await waitUntil(session, "Step Out to stop in the caller") {
            $0.frames.first?.name == caller && !$0.frames.contains { $0.name.contains("twice") }
        }
        session.stop()
    }

    // MARK: - Source path spellings

    /// `swift build` records the realpath of the package, while the editor holds `/var/…`.
    func testBreakpointsChangedDuringASessionStillBind() async throws {
        let adapter = try await requireAdapter()
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("main.swift")
        try Self.fourLines.write(to: source, atomically: true, encoding: .utf8)
        let physical = try physicalPath(source)
        XCTAssertNotEqual(physical, source.path, "the temporary folder must have two spellings")
        let binary = root.appendingPathComponent("probe")
        try await LLDBDAPSpike.compileExecutable(source: URL(fileURLWithPath: physical), binary: binary)

        let session = DAPDebugSession()
        defer { session.stop() }
        await session.launch(adapterPath: adapter, program: binary, workingDirectory: root,
                             lineBreakpoints: [source.path: [1, 3]])
        try await waitUntil(session, "the launch breakpoint") { $0.frames.first?.line == 1 }
        // Line 3 is removed and line 4 added while stopped.
        await session.setLineBreakpoints([source.path: [1, 4]])
        session.resume()
        try await waitUntil(session, "the added breakpoint, not the removed one") { $0.frames.first?.line == 4 }
    }

    /// A source folder that links out of the package is recorded under its in-package spelling.
    func testABreakpointInALinkedSourceFolderBinds() async throws {
        let adapter = try await requireAdapter()
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let sources = root.appendingPathComponent("package/Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sources.appendingPathComponent("App"), withDestinationURL: outside)
        try Self.fourLines.write(to: outside.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        let recorded = try physicalPath(sources) + "/App/main.swift"
        let binary = root.appendingPathComponent("probe")
        try await LLDBDAPSpike.compileExecutable(source: URL(fileURLWithPath: recorded), binary: binary)

        let session = DAPDebugSession()
        defer { session.stop() }
        await session.launch(adapterPath: adapter, program: binary, workingDirectory: root,
                             lineBreakpoints: [sources.path + "/App/main.swift": [2]])
        try await waitUntil(session, "the breakpoint in the linked folder") { $0.frames.first?.line == 2 }
    }

    func testEverySpellingOfASourceFileIsOffered() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let package = root.appendingPathComponent("package", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: package.appendingPathComponent("App"), withDestinationURL: outside)
        try "".write(to: outside.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        let written = package.path + "/App/main.swift"

        XCTAssertEqual(Set(DAPDebugSession.sourceSpellings(written)), [
            written,
            try physicalPath(package) + "/App/main.swift",
            try physicalPath(outside) + "/main.swift",
        ])
        let plain = try physicalPath(outside) + "/main.swift"
        XCTAssertEqual(DAPDebugSession.sourceSpellings(plain), [plain])
        XCTAssertEqual(DAPDebugSession.sourceSpellings("/nowhere/main.swift"), ["/nowhere/main.swift"])
    }

    private static let fourLines = """
    let a = 1
    let b = a + 1
    let c = b + 1
    print(c)
    """

    private func requireAdapter() async throws -> String {
        guard ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP"] == "1" else {
            throw XCTSkip("Set UMBRA_LLDB_DAP=1 to run the lldb-dap session")
        }
        let userPath = ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
        guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
            throw XCTSkip("lldb-dap was not found")
        }
        return adapter
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-paths-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func physicalPath(_ url: URL) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return try XCTUnwrap(realpath(url.path, &buffer).map { String(cString: $0) })
    }

    private func waitUntil(
        _ session: DAPDebugSession, _ description: String, matches: (DAPDebugSession) -> Bool
    ) async throws {
        for _ in 0..<80 {
            if session.isStopped, matches(session) { return }
            if case .failed(let message) = session.state {
                XCTFail(message)
                throw WaitEnded()
            }
            if case .terminated = session.state {
                XCTFail("the session ended while waiting for \(description). \(session.failureSummary)")
                throw WaitEnded()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("timed out waiting for \(description). \(session.failureSummary)")
        throw WaitEnded()
    }
}

private struct WaitEnded: Error {}

@MainActor
extension DAPDebugSession {
    var failureSummary: String {
        let names = variables.map { "\($0.name)=\($0.value)" }.joined(separator: ", ")
        return "state=\(state) frames=\(frames.map { "\($0.name):\($0.line)" }) variables=\(names)"
    }
}
