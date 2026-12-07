import XCTest
@testable import JavaIntelligence

final class GradleCommandRunnerTests: XCTestCase {
    // MARK: - Executable resolution

    func testResolverPrefersExecutableGradlewOverPath() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeExecutableFile(at: dir.appendingPathComponent("gradlew"))

        let resolver = GradleExecutableResolver(processRunner: FakeProcessRunner(output: "/opt/homebrew/bin/gradle\n"))
        let resolved = try XCTUnwrap(resolver.resolve(projectDirectory: dir))
        XCTAssertEqual(resolved.executable, dir.appendingPathComponent("gradlew"))
        XCTAssertEqual(resolved.leadingArguments, [])
    }

    func testResolverRunsNonExecutableGradlewThroughShell() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = dir.appendingPathComponent("gradlew")
        try "echo hi".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: wrapper.path)

        let resolver = GradleExecutableResolver(processRunner: FakeProcessRunner(output: ""))
        let resolved = try XCTUnwrap(resolver.resolve(projectDirectory: dir))
        XCTAssertEqual(resolved.executable, URL(fileURLWithPath: "/bin/sh"))
        XCTAssertEqual(resolved.leadingArguments, [wrapper.path])
    }

    func testResolverFallsBackToGradleOnPath() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let resolver = GradleExecutableResolver(processRunner: FakeProcessRunner(output: "/opt/homebrew/bin/gradle\n"))
        let resolved = try XCTUnwrap(resolver.resolve(projectDirectory: dir))
        XCTAssertEqual(resolved.executable, URL(fileURLWithPath: "/opt/homebrew/bin/gradle"))
        XCTAssertEqual(resolved.leadingArguments, [])
    }

    func testResolverReturnsNilWhenNothingFound() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let resolver = GradleExecutableResolver(processRunner: FakeProcessRunner(output: ""))
        XCTAssertNil(resolver.resolve(projectDirectory: dir))
    }

    // MARK: - Trust store

    func testTrustStoreRoundTripsThroughFile() throws {
        let storeURL = try makeTempDir().appendingPathComponent("trust.json")
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        let trustedRoot = URL(fileURLWithPath: "/tmp/some-project")
        let declinedRoot = URL(fileURLWithPath: "/tmp/other-project")

        let store = ProjectTrustStore(storeURL: storeURL)
        XCTAssertNil(store.decision(for: trustedRoot))
        store.setTrusted(true, for: trustedRoot)
        store.setTrusted(false, for: declinedRoot)

        let reloaded = ProjectTrustStore(storeURL: storeURL)
        XCTAssertEqual(reloaded.decision(for: trustedRoot), true)
        XCTAssertTrue(reloaded.isTrusted(trustedRoot))
        XCTAssertEqual(reloaded.decision(for: declinedRoot), false)
        XCTAssertFalse(reloaded.isTrusted(declinedRoot))
    }

    func testTrustStoreTrustOverridesEarlierDecline() {
        let store = ProjectTrustStore(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let root = URL(fileURLWithPath: "/tmp/flip-flop")
        store.setTrusted(false, for: root)
        XCTAssertEqual(store.decision(for: root), false)
        store.setTrusted(true, for: root)
        XCTAssertEqual(store.decision(for: root), true)
    }

    // MARK: - GradleCommandRunner: trust gate + command construction

    func testRunRefusesUntrustedRoot() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProjectTrustStore(storeURL: dir.appendingPathComponent("trust.json"))
        let launcher = RecordingLauncher(result: .init(exitCode: 0, stdout: "", stderr: ""))
        let runner = GradleCommandRunner(
            trustStore: store,
            launcher: launcher,
            resolver: GradleExecutableResolver(processRunner: FakeProcessRunner(output: "/usr/bin/gradle"))
        )

        do {
            _ = try await runner.run(projectDirectory: dir, tasks: ["tasks"], javaHome: nil)
            XCTFail("expected untrusted error")
        } catch GradleCommandError.untrusted(let root) {
            XCTAssertEqual(root, dir)
        }
        let launchCount = await launcher.launchCount
        XCTAssertEqual(launchCount, 0, "launcher should never be invoked for an untrusted root")
    }

    func testRunBuildsCommandWithTasksArgumentsAndJavaHome() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeExecutableFile(at: dir.appendingPathComponent("gradlew"))

        let store = ProjectTrustStore(storeURL: dir.appendingPathComponent("trust.json"))
        store.setTrusted(true, for: dir)
        let launcher = RecordingLauncher(result: .init(exitCode: 0, stdout: "ok", stderr: ""))
        let runner = GradleCommandRunner(trustStore: store, launcher: launcher, resolver: GradleExecutableResolver())

        let javaHome = URL(fileURLWithPath: "/fake/jdk-21")
        let result = try await runner.run(
            projectDirectory: dir,
            tasks: ["umbraProjectModel"],
            arguments: ["-PoutputFile=/tmp/model.json"],
            javaHome: javaHome
        )
        XCTAssertEqual(result.stdout, "ok")

        let capturedCommand = await launcher.lastCommand
        let command = try XCTUnwrap(capturedCommand)
        XCTAssertEqual(command.executable, dir.appendingPathComponent("gradlew"))
        XCTAssertEqual(command.currentDirectory, dir)
        XCTAssertEqual(command.arguments, ["--console=plain", "umbraProjectModel", "-PoutputFile=/tmp/model.json"])
        XCTAssertEqual(command.environment["JAVA_HOME"], javaHome.path)
    }

    func testRunPassesOutputHandlerThroughToLauncher() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeExecutableFile(at: dir.appendingPathComponent("gradlew"))
        let store = ProjectTrustStore(storeURL: dir.appendingPathComponent("trust.json"))
        store.setTrusted(true, for: dir)
        let emitted = [
            GradleOutputLine(stream: .stdout, text: "> Task :umbraProjectModel"),
            GradleOutputLine(stream: .stderr, text: "warning: deprecated")
        ]
        let launcher = RecordingLauncher(result: .init(exitCode: 0, stdout: "", stderr: ""), linesToEmit: emitted)
        let runner = GradleCommandRunner(trustStore: store, launcher: launcher, resolver: GradleExecutableResolver())

        let received = LineCollector()
        _ = try await runner.run(
            projectDirectory: dir,
            tasks: ["tasks"],
            javaHome: nil,
            output: { line in received.append(line) }
        )
        XCTAssertEqual(received.lines.map(\.text), emitted.map(\.text))
    }

    func testGradleReplaySettingsStayInMemoryAndAreEvictedWithHistory() async throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gradle = directory.appendingPathComponent("gradle")
        let javaHome = directory.appendingPathComponent("jdk")
        let executable = gradle.appendingPathComponent("bin/gradle")
        for file in [
            executable, gradle.appendingPathComponent("lib/gradle-launcher-9.4.1.jar"),
            javaHome.appendingPathComponent("release"), javaHome.appendingPathComponent("bin/java")
        ] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try makeExecutableFile(at: file)
        }
        let trust = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        trust.setTrusted(true, for: directory)
        let history = GradleTestHistory(directory: directory.appendingPathComponent("history"))
        let summary = try await history.begin(root: directory, tasks: [":test"])
        let runDirectory = history.directory(for: summary.id)
        defer { GradleLaunchSnapshot.discard(for: runDirectory) }
        let launcher = RecordingLauncher(result: .init(exitCode: 0, stdout: "", stderr: ""))
        let runner = GradleCommandRunner(
            trustStore: trust, launcher: launcher,
            resolver: GradleExecutableResolver(processRunner: FakeProcessRunner(output: executable.path))
        )
        let result = try await runner.run(
            projectDirectory: directory, tasks: summary.tasks, javaHome: javaHome,
            environmentOverrides: ["TEST_CREDENTIAL": "in-memory fixture"], snapshotDirectory: runDirectory
        )

        XCTAssertEqual(result.exitCode, 0)
        let replay = try GradleLaunchSnapshot.load(from: runDirectory)
        XCTAssertEqual(replay.environment["TEST_CREDENTIAL"], "in-memory fixture")
        try replay.validate(root: directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: runDirectory.path), ["summary.json"])

        try await history.finish(summary, state: .finished, exitCode: 0, message: "Finished", days: 0, bytes: 0)
        try await history.evict(days: 0, bytes: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runDirectory.path))
        XCTAssertThrowsError(try GradleLaunchSnapshot.load(from: runDirectory))
    }

    func testExactReplayThroughARealCachedWrapper() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["PENUMBRA_GRADLE_WRAPPER_FIXTURE"],
              let jdk = environment["PENUMBRA_GRADLE_FIXTURE_JDK"] else {
            throw XCTSkip("Set PENUMBRA_GRADLE_WRAPPER_FIXTURE and PENUMBRA_GRADLE_FIXTURE_JDK to use the offline Gradle fixture.")
        }
        let root = URL(filePath: fixture)
        let javaHome = URL(filePath: jdk)
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let trust = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        trust.setTrusted(true, for: root)
        let history = GradleTestHistory(directory: directory)
        let tasks = [":composite:test", "--rerun"]
        let arguments = ["--tests", "fixture.SameTest.includedOnly", "--offline", "--no-configuration-cache"]
        let original = try await history.begin(root: root, tasks: tasks)
        let wrapperHome = root.appendingPathComponent("gradle-home").path
        let runner = GradleCommandRunner(trustStore: trust)
        let originalDirectory = history.directory(for: original.id)
        defer { GradleLaunchSnapshot.discard(for: originalDirectory) }
        let originalResult = try await runner.run(
            projectDirectory: root, tasks: tasks, arguments: arguments, javaHome: javaHome,
            environmentOverrides: ["GRADLE_USER_HOME": wrapperHome], snapshotDirectory: originalDirectory
        )
        XCTAssertEqual(originalResult.exitCode, 0, originalResult.stderr)
        let launch = try GradleLaunchSnapshot.load(from: originalDirectory)
        XCTAssertEqual(launch.executable, root.appendingPathComponent("gradlew"))
        XCTAssertTrue(GradleTestRetryPlan.supportsTaskRerun(launch.gradleVersion))

        let retry = try await history.begin(root: root, tasks: tasks, original: original.id)
        let session = GradleTestSession(id: retry.id, directory: history.directory(for: retry.id))
        let result = try await runner.run(
            projectDirectory: root, tasks: launch.tasks, arguments: launch.arguments, javaHome: nil,
            instrumentationArguments: GradleTestSidecar.arguments(for: session), replay: launch
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let update = await session.seal(unfinished: .unknown)
        let tests = update.nodes.filter(\.isTest)
        XCTAssertEqual(tests.map(\.event.name), ["includedOnly"])
        XCTAssertEqual(tests.map(\.event.includedBuildName), ["composite"])
        XCTAssertEqual(tests.map(\.outcome), [.passed])
    }

    // MARK: - SystemGradleProcessLauncher: real process behavior (no Gradle needed)

    func testSystemLauncherCapturesStdoutStderrAndExitCode() async throws {
        let command = GradleCommand(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' 'a'; echo err-marker >&2; exit 3"],
            currentDirectory: FileManager.default.temporaryDirectory,
            environment: [:]
        )
        let result = try await SystemGradleProcessLauncher().launch(command, timeout: .seconds(30))
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.stdout.count, 300_000, "large stdout should be fully drained, not deadlocked on a full pipe")
        XCTAssertTrue(result.stderr.contains("err-marker"))
    }

    /// Regression for a real hang: without an explicitly closed stdin, a spawned Gradle client
    /// inherits Umbra's own (possibly a live terminal's), and its interactive-cancellation listener
    /// thread blocks on it forever -- the JVM never exits even though the build already finished.
    /// `cat` with no args reads stdin until EOF and echoes nothing; it only completes promptly if
    /// its stdin is actually closed/empty, not a still-open, never-written-to pipe.
    func testSystemLauncherClosesChildStandardInput() async throws {
        let command = GradleCommand(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            currentDirectory: FileManager.default.temporaryDirectory,
            environment: [:]
        )
        let start = Date()
        let result = try await SystemGradleProcessLauncher().launch(command, timeout: .seconds(10))
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertLessThan(
            Date().timeIntervalSince(start), 5,
            "cat should see immediate EOF on a closed stdin, not block reading from an inherited terminal"
        )
    }

    func testSystemLauncherStreamsOutputLinesLive() async throws {
        let command = GradleCommand(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo a; echo b >&2; printf c"],
            currentDirectory: FileManager.default.temporaryDirectory,
            environment: [:]
        )
        let received = LineCollector()
        let result = try await SystemGradleProcessLauncher().launch(command, timeout: .seconds(10)) { line in
            received.append(line)
        }
        XCTAssertEqual(result.exitCode, 0)
        let lines = received.lines
        XCTAssertEqual(lines.filter { $0.stream == .stdout }.map(\.text), ["a", "c"])
        XCTAssertEqual(lines.filter { $0.stream == .stderr }.map(\.text), ["b"])
    }

    func testSystemLauncherTimesOutAndKillsProcess() async throws {
        let command = GradleCommand(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"],
            currentDirectory: FileManager.default.temporaryDirectory,
            environment: [:]
        )
        let start = Date()
        do {
            _ = try await SystemGradleProcessLauncher().launch(command, timeout: .milliseconds(300))
            XCTFail("expected a timeout")
        } catch GradleCommandError.timedOut {
            XCTAssertLessThan(Date().timeIntervalSince(start), 10, "should not wait for the full sleep duration")
        }
    }

    func testSystemLauncherHonorsTaskCancellation() async throws {
        let command = GradleCommand(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"],
            currentDirectory: FileManager.default.temporaryDirectory,
            environment: [:]
        )
        let expectation = expectation(description: "cancelled")
        let task = Task {
            do {
                _ = try await SystemGradleProcessLauncher().launch(command, timeout: .seconds(30))
                XCTFail("expected cancellation")
            } catch GradleCommandError.cancelled {
                expectation.fulfill()
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await fulfillment(of: [expectation], timeout: 10)
    }

    func testSystemLauncherThrowsExecutableNotFound() async throws {
        let command = GradleCommand(
            executable: URL(fileURLWithPath: "/does/not/exist/gradlew"),
            arguments: [],
            currentDirectory: FileManager.default.temporaryDirectory,
            environment: [:]
        )
        do {
            _ = try await SystemGradleProcessLauncher().launch(command, timeout: .seconds(5))
            XCTFail("expected executableNotFound")
        } catch GradleCommandError.executableNotFound {
            // expected
        }
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeExecutableFile(at url: URL) throws {
        try "#!/bin/sh\necho hi\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

private struct FakeProcessRunner: ProcessRunning {
    let output: String
    func run(executable: String, arguments: [String], currentDirectory: URL?, environment: [String: String]?) throws -> String {
        output
    }
}

/// Records lines in the order the handler is called. Not an actor, and the handler does not hop
/// through a `Task`: unordered tasks could swap two lines and make the assertions flaky.
private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [GradleOutputLine] = []
    func append(_ line: GradleOutputLine) { lock.withLock { stored.append(line) } }
    var lines: [GradleOutputLine] { lock.withLock { stored } }
}

private actor RecordingLauncher: GradleProcessLaunching {
    private let result: GradleCommandResult
    /// Lines to feed to `output` before returning, so tests can assert the runner wires it through.
    private let linesToEmit: [GradleOutputLine]
    private(set) var lastCommand: GradleCommand?
    private(set) var launchCount = 0

    init(result: GradleCommandResult, linesToEmit: [GradleOutputLine] = []) {
        self.result = result
        self.linesToEmit = linesToEmit
    }

    func launch(_ command: GradleCommand, timeout: Duration, output: GradleOutputHandler?) async throws -> GradleCommandResult {
        lastCommand = command
        launchCount += 1
        for line in linesToEmit { output?(line) }
        return result
    }
}
