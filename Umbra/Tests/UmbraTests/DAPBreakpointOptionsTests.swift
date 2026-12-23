@testable import Umbra
import XCTest

/// Breakpoint options and Swift error breakpoints against a real `lldb-dap` (`UMBRA_LLDB_DAP=1`).
@MainActor
final class DAPBreakpointOptionsTests: XCTestCase {
    private static let program = """
    struct Boom: Error {}
    func fail() throws { throw Boom() }
    var total = 0
    for index in 0..<10 {
        total += index
    }
    do { try fail() } catch { total += 1 }
    print(total)
    """

    func testAConditionStopsOnlyWhenTrue() async throws {
        var breakpoint: DAPLineBreakpoint = 5
        breakpoint.condition = "index == 3"
        try await run([breakpoint]) { session, _ in
            try await self.wait("the conditional stop", session) { $0.isStopped && !$0.variables.isEmpty }
            let index = await session.evaluate("index")
            XCTAssertTrue(index?.contains("3") == true, "\(index ?? "nil")")
        }
    }

    func testAHitCountStopsOnTheNthHitOnce() async throws {
        var breakpoint: DAPLineBreakpoint = 5
        breakpoint.hitCount = 4
        try await run([breakpoint]) { session, _ in
            try await self.wait("the fourth hit", session) { $0.isStopped && !$0.variables.isEmpty }
            let index = await session.evaluate("index")
            XCTAssertTrue(index?.contains("3") == true, "\(index ?? "nil")")
            session.resume()
            try await self.wait("the end of the program", session) { $0.state == .terminated }
        }
    }

    func testALogPointWritesWithoutStopping() async throws {
        var breakpoint: DAPLineBreakpoint = 5
        breakpoint.suspends = false
        breakpoint.logsHit = true
        breakpoint.logExpression = "index"
        try await run([breakpoint]) { session, _ in
            try await self.wait("the end of the program", session) { $0.state == .terminated }
            let text = Self.log(session)
            XCTAssertEqual(text.components(separatedBy: "Breakpoint reached at main.swift:5").count - 1, 10, text)
            XCTAssertTrue(text.contains("9"), text)
        }
    }

    func testASuspendingBreakpointLogsAndIsRemovedOnceHit() async throws {
        var breakpoint: DAPLineBreakpoint = 5
        breakpoint.logExpression = "total"
        breakpoint.removeOnceHit = true
        var removed: [UUID] = []
        try await run([breakpoint], configure: { $0.onBreakpointRemoved = { removed.append($0) } }) { session, _ in
            try await self.wait("the stop", session) { $0.isStopped }
            try await self.wait("the log line", session) { Self.log($0).contains("total = ") }
            XCTAssertEqual(removed, [breakpoint.id])
        }
    }

    func testASwiftErrorStopsWhereItIsThrown() async throws {
        try await run([], configure: { $0.breaksOnSwiftThrow = true }) { session, _ in
            try await self.wait("the throw", session) { $0.isStopped && !$0.frames.isEmpty }
            XCTAssertTrue(session.frames.contains { $0.line == 2 }, "\(session.frames)")
        }
    }

    func testAttachingStopsAtABreakpointAndStoppingLeavesTheProgramRunning() async throws {
        let adapter = try await requireAdapter()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-attach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("main.swift")
        let beat = root.appendingPathComponent("beat")
        try """
        import Foundation
        var count = 0
        while count < 6000 {
            count += 1
            try? "\\(count)".write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
            usleep(10_000)
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let binary = root.appendingPathComponent("loop")
        try await LLDBDAPSpike.compileExecutable(source: source, binary: binary)
        let program = Process()
        program.executableURL = binary
        program.arguments = [beat.path]
        try program.run()
        defer { program.terminate() }

        let started = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: beat.path), ContinuousClock.now < started {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(IDEProcessList.current().contains { $0.processID == program.processIdentifier })

        let session = DAPDebugSession()
        defer { session.stop() }
        await session.attach(
            adapterPath: adapter, processID: program.processIdentifier, name: "loop",
            lineBreakpoints: [source.path: [4]])
        try await wait("the breakpoint in the running program", session) { $0.isStopped }
        session.stop()

        // The count moves again only if the program survived the detach and was resumed.
        let before = try String(contentsOf: beat, encoding: .utf8)
        let deadline = ContinuousClock.now + .seconds(10)
        while try String(contentsOf: beat, encoding: .utf8) == before {
            guard ContinuousClock.now < deadline else { return XCTFail("the program did not keep running") }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(program.isRunning)
    }

    /// Launch Settings' variables reach the program, and what it inherited stays.
    func testEnvironmentVariablesAreAddedToTheLaunchedProgram() async throws {
        let adapter = try await requireAdapter()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("main.swift")
        try """
        import Foundation
        let values = ProcessInfo.processInfo.environment
        print("added=\\(values["UMBRA_ADDED"] ?? "no") home=\\(values["HOME"] != nil)")
        """.write(to: source, atomically: true, encoding: .utf8)
        let binary = root.appendingPathComponent("env")
        try await LLDBDAPSpike.compileExecutable(source: source, binary: binary)
        let settings = IDESwiftLaunchSettings(environment: "UMBRA_ADDED='two words' broken =x")

        let session = DAPDebugSession()
        defer { session.stop() }
        await session.launch(
            adapterPath: adapter, program: binary, workingDirectory: root, lineBreakpoints: [:],
            environment: settings.environmentVariables)
        try await wait("the end of the program", session) { $0.state == .terminated }
        try await wait("its output", session) { Self.log($0).contains("added=") }
        XCTAssertTrue(Self.log(session).contains("added=two words home=true"), Self.log(session))
    }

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

    private static func log(_ session: DAPDebugSession) -> String {
        session.console.chunks.map { $0.endsLine ? $0.text + "\n" : $0.text }.joined()
    }

    private func run(
        _ breakpoints: [DAPLineBreakpoint], configure: (DAPDebugSession) -> Void = { _ in },
        body: (DAPDebugSession, URL) async throws -> Void
    ) async throws {
        let adapter = try await requireAdapter()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-options-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("main.swift")
        try Self.program.write(to: source, atomically: true, encoding: .utf8)
        let binary = root.appendingPathComponent("probe")
        try await LLDBDAPSpike.compileExecutable(source: source, binary: binary)

        let session = DAPDebugSession()
        configure(session)
        defer { session.stop() }
        await session.launch(
            adapterPath: adapter, program: binary, workingDirectory: root,
            lineBreakpoints: breakpoints.isEmpty ? [:] : [source.path: breakpoints]
        )
        try await body(session, source)
    }

    private func wait(
        _ label: String, _ session: DAPDebugSession, until done: (DAPDebugSession) -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(session) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(label): \(session.state) \(Self.log(session))")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
