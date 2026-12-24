import Foundation
@testable import Umbra
import XCTest

/// The Docker panel's calls to `docker`, against a stand-in: a shell script that answers as Docker does. No daemon
/// is needed, and Docker's failures, which are hard to cause on purpose, are the interesting part.
@MainActor
final class IDEDockerCLITests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var directory: URL!

    override func setUp() async throws {
        try await MainActor.run {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("docker cli-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run { try? FileManager.default.removeItem(at: directory) }
    }

    /// A `docker` that writes its arguments to `arguments`, one per line, then runs `body`.
    private func docker(_ body: String) throws -> IDEDockerCLI {
        let executable = directory.appendingPathComponent("docker")
        let script = """
        #!/bin/sh
        cd "$(dirname "$0")"
        printf '%s\\n' "$@" > arguments
        \(body)
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return IDEDockerCLI(executable: executable)
    }

    private func arguments() throws -> [String] {
        try String(contentsOf: directory.appendingPathComponent("arguments"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func message(_ work: () async throws -> Void, line: UInt = #line) async -> String {
        do {
            try await work()
            XCTFail("Expected a failure", line: line)
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    /// Reads a stream beside the test, so a stream that never ends is a failure and not a hang.
    @MainActor
    private final class Reader {
        private(set) var text = ""
        private(set) var ended = false
        private var reading: Task<Void, Never>?

        init(_ chunks: AsyncStream<Data>) {
            reading = Task { [weak self] in
                // swiftlint:disable:next optional_data_string_conversion
                for await chunk in chunks { self?.text += String(decoding: chunk, as: UTF8.self) }
                if !Task.isCancelled { self?.ended = true }
            }
        }

        deinit { reading?.cancel() }
    }

    // MARK: Results

    func testContainersAreReadOneJSONObjectPerLine() async throws {
        let cli = try docker("""
        echo '{"ID":"a1","Names":"web","Image":"nginx:1","Status":"Up 2 hours","State":"running","Ports":"80/tcp","Extra":1}'
        echo '{"ID":"b2","Names":"db","Image":"postgres","Status":"Exited (0)","State":"exited","Ports":""}'
        echo '{"ID":"c3","Names":"old","Image":"x","Status":"Dead","State":"dead","Ports":""}'
        """)
        let containers = try await cli.containers(in: "remote")
        XCTAssertEqual(containers.map(\.name), ["web", "db", "old"])
        XCTAssertEqual(containers.map(\.primaryAction), [.stop, .start, nil], "A dead container can be neither started nor stopped.")
        XCTAssertEqual(try arguments().prefix(4), ["--context", "remote", "container", "ls"])
    }

    func testNoContainersIsAnEmptyListAndNotAnError() async throws {
        let containers = try await docker("exit 0").containers(in: "default")
        XCTAssertTrue(containers.isEmpty)
    }

    func testAWarningOnStandardErrorDoesNotReachTheParser() async throws {
        let cli = try docker("""
        echo 'WARNING: daemon is not using the default seccomp profile' >&2
        echo '{"ID":"a1","CPUPerc":"0.5%","MemUsage":"12MiB / 7GiB"}'
        """)
        let usage = try await cli.containerUsage(in: "default")
        XCTAssertEqual(usage.map(\.memoryUsed), ["12MiB"])
    }

    // MARK: Failures

    func testAFailureShowsDockersOwnMessage() async throws {
        let cli = try docker("echo partial; echo 'Cannot connect to the Docker daemon.' >&2; exit 1")
        let text = await message { _ = try await cli.containers(in: "default") }
        XCTAssertEqual(text, "Cannot connect to the Docker daemon.")
    }

    func testASilentFailureNamesItsExitStatus() async throws {
        let cli = try docker("exit 125")
        let text = await message { try await cli.perform(.restart, on: "a1", in: "default") }
        XCTAssertTrue(text.contains("125"), text)
    }

    func testAnExecutableThatIsGoneIsAnErrorAndNotAnEmptyList() async throws {
        let cli = IDEDockerCLI(executable: directory.appendingPathComponent("missing"))
        _ = await message { _ = try await cli.containers(in: "default") }
        let available = try await cli.pluginAvailable("compose")
        XCTAssertFalse(available)
    }

    /// `docker` must see the end of its input, or a password prompt would hang the panel.
    func testDockerCannotWaitForInput() async throws {
        let cli = try docker("if read line; then echo got; else echo closed; fi")
        let context = try await cli.currentContext()
        XCTAssertEqual(context, "closed")
    }

    // MARK: Streaming and cancelling

    func testFollowedLogsArriveWhileDockerRunsAndCancellingStopsIt() async throws {
        let cli = try docker("echo $$ > pid; echo out; echo err >&2; exec sleep 600")
        let (chunks, continuation) = AsyncStream<Data>.makeStream()
        let following = Task { try await cli.followLogs(for: "a1", in: "default", chunks: continuation) }
        let log = Reader(chunks)
        await waitForCondition("both lines") { log.text.contains("err\n") }
        XCTAssertEqual(log.text, "out\nerr\n")

        let written = try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(written.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0, "Docker is still running while its output is read.")

        following.cancel()
        await waitForCondition("the stream to end, or the log view waits for ever") { log.ended }
        do {
            try await following.value
            XCTFail("A cancelled follow must not look like a finished one")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await waitForCondition("docker to exit") { kill(pid, 0) != 0 }
    }

    func testAFailedStreamStillEnds() async throws {
        let cli = try docker("echo 'No such container: a1' >&2; exit 1")
        let (chunks, continuation) = AsyncStream<Data>.makeStream()
        let log = Reader(chunks)
        let text = await message { try await cli.followLogs(for: "a1", in: "default", chunks: continuation) }
        XCTAssertEqual(text, "No such container: a1")
        await waitForCondition("the stream to end") { log.ended }
        XCTAssertEqual(log.text, "No such container: a1\n")
    }

    /// "Not installed" is an answer the panel caches; a cancelled question is not one.
    func testACancelledPluginCheckDoesNotReportTheMissingPlugin() async throws {
        let cli = try docker("echo > started; exec sleep 600")
        let check = Task { try await cli.pluginAvailable("compose") }
        let started = directory.appendingPathComponent("started").path
        await waitForCondition("docker to start") { FileManager.default.fileExists(atPath: started) }
        check.cancel()
        do {
            let available = try await check.value
            XCTFail("Answered \(available)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // MARK: Arguments

    func testComposeRunsBesideItsFileAndKeepsTheServiceApartFromOptions() async throws {
        let project = directory.appendingPathComponent("my project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent("compose.yaml")
        let cli = try docker("")
        try await cli.compose(.up, file: file, service: "--web", in: "default", chunks: AsyncStream<Data>.makeStream().continuation)
        XCTAssertEqual(try arguments(), [
            "--context", "default", "compose", "--ansi", "never", "--file", file.path,
            "--project-directory", project.path, "up", "--detach", "--", "--web"
        ])
    }

    func testAnImageNameCannotBecomeAnOption() async throws {
        let cli = try docker("")
        _ = try await cli.pullImage("--all-tags", in: "default")
        XCTAssertEqual(try arguments().suffix(2), ["--", "--all-tags"])
    }
}
