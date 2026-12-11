import Foundation
import JavaIntelligence
import SubprocessKit
import XCTest
@testable import Umbra

/// Rerun from Test Results with a debugger and with JaCoCo, through a real `IDEWorkspace`, a real
/// Gradle wrapper, a real JDK and the real debug adapter: the rerun must attach to a *fresh* test
/// worker and stop at the breakpoint again, and must make a new coverage report the Coverage panel
/// shows.
///
/// Needs the offline fixture, generated with
///
///     python3 Scripts/gradle-test-runner-fixture.py --gradle … --java-home … --root <dir> \
///         --wrapper-cache ~/.gradle/wrapper/dists/gradle-<version>-bin
///
/// and `PENUMBRA_GRADLE_WRAPPER_FIXTURE=<dir>`, `PENUMBRA_GRADLE_FIXTURE_JDK=<jdk home>`. The shared
/// stores (trust, JDK choice, breakpoints) are redirected under XCTest; the Gradle test history is a
/// process-wide singleton in Application Support, so `tearDown` deletes the sessions this test made.
@MainActor
final class IDEGradleInstrumentedRerunTests: XCTestCase, @unchecked Sendable {
    private var workspace: IDEWorkspace!
    private var root: URL!
    private var savedGradleHome: String?
    private var knownSessions: Set<UUID> = []

    override func setUp() async throws {
        let (root, jdkPath) = try await MainActor.run {
            let environment = ProcessInfo.processInfo.environment
            guard let fixture = environment["PENUMBRA_GRADLE_WRAPPER_FIXTURE"],
                  let jdkPath = environment["PENUMBRA_GRADLE_FIXTURE_JDK"] else {
                throw XCTSkip("Set PENUMBRA_GRADLE_WRAPPER_FIXTURE and PENUMBRA_GRADLE_FIXTURE_JDK to use the offline Gradle fixture.")
            }
            try Self.ensureJaCoCoJars()
            IDEWorkspace.isSessionPersistenceEnabled = false
            let root = URL(filePath: fixture).resolvingSymlinksInPath()
            self.root = root
            savedGradleHome = environment["GRADLE_USER_HOME"]
            setenv("GRADLE_USER_HOME", root.appendingPathComponent("gradle-home").path, 1)
            return (root, jdkPath)
        }
        let sessions = await GradleTestHistory.shared.list(root: root).map(\.id)
        try await MainActor.run {
            knownSessions = Set(sessions)
            IDESharedServices.shared.gradleTrust.setTrusted(true, for: root)
            workspace = IDEWorkspace()
            let installation = try XCTUnwrap(JDKLocator().installation(atUserSelected: URL(filePath: jdkPath)), "no JDK at \(jdkPath)")
            workspace.javaSupport.jdk.chooseAsDefault(installation)
            workspace.bootstrap()
            workspace.openProjectFolder(root)
        }
        let synced = await waitUntil(seconds: 180) { self.workspace.gradle.model?.subprojects.contains { $0.path == ":alpha" } == true }
        await MainActor.run {
            XCTAssertTrue(synced, "the fixture never synced: \(self.workspace.gradle.syncState)")
        }
    }

    override func tearDown() async throws {
        let context = await MainActor.run { () -> (URL?, Set<UUID>) in
            workspace?.teardown()
            workspace = nil
            return (root, knownSessions)
        }
        if let root = context.0 {
            for summary in await GradleTestHistory.shared.list(root: root) where !context.1.contains(summary.id) {
                try? FileManager.default.removeItem(at: GradleTestHistory.shared.directory(for: summary.id))
            }
        }
        await MainActor.run {
            if let savedGradleHome { setenv("GRADLE_USER_HOME", savedGradleHome, 1) } else { unsetenv("GRADLE_USER_HOME") }
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
    }

    // MARK: - Debugger

    func testDebuggerRerunAttachesToAFreshWorkerAndStopsAtTheBreakpointAgain() async throws {
        let (scope, method) = try await alphaPassScope()
        workspace.debugger.addBreakpoint(JavaBreakpoint(filePath: method.sourceFile.path, line: method.line))

        workspace.javaRun.debugTests(scope: scope, title: "SameTest.pass")
        let firstWorker = try await stopAtTheBreakpointAndIdentifyTheWorker(line: method.line)
        workspace.debugger.resume()
        let first = try await finishedSummary(after: nil)
        XCTAssertEqual(first.state, .finished)

        // Rerun from Test Results: the panel's button.
        workspace.javaRun.retryGradleTests(.complete)
        let secondWorker = try await stopAtTheBreakpointAndIdentifyTheWorker(line: method.line)
        XCTAssertNotEqual(secondWorker, firstWorker, "the rerun must debug a new test worker, not the one that finished")
        workspace.debugger.resume()
        let second = try await finishedSummary(after: first.id)
        XCTAssertEqual(second.original, first.id, "the rerun is recorded against the original run")
        XCTAssertEqual(second.state, .finished)
        XCTAssertEqual(workspace.testResults.gradle.count(for: .passed), 1, "the rerun's results are the new run's")
    }

    // MARK: - JaCoCo

    func testJaCoCoRerunMakesANewReportTheCoveragePanelShows() async throws {
        let (scope, _) = try await alphaPassScope()
        workspace.javaRun.runTests(scope: scope, title: "SameTest.pass", instrumentation: .coverage)
        let first = try await coverageSnapshot(differentFrom: nil)
        let firstExecution = try XCTUnwrap(first.executionFiles.first)
        let firstModified = try modificationDate(firstExecution)
        _ = try await finishedSummary(after: nil)
        try assertGreeterIsPartlyCovered()

        // Make sure a second report cannot be mistaken for the first by its timestamp.
        try await Task.sleep(for: .milliseconds(1_100))
        workspace.javaRun.retryGradleTests(.complete)
        let second = try await coverageSnapshot(differentFrom: first.runID)
        XCTAssertNotEqual(second.runDirectory, first.runDirectory, "the rerun wrote to a new run directory")
        let secondExecution = try XCTUnwrap(second.executionFiles.first)
        XCTAssertNotEqual(secondExecution, firstExecution)
        XCTAssertGreaterThan(try modificationDate(secondExecution), firstModified, "fresh execution data")
        XCTAssertGreaterThan(try size(of: secondExecution), 0)
        try assertGreeterIsPartlyCovered()
        XCTAssertTrue(workspace.showsCoverageTab || IDEPreferences.shared.javaCoverageOpensWindow == false)
        let summary = try await finishedSummary(after: nil)
        XCTAssertNotNil(summary.original, "the second launch is a rerun of the first")
    }

    // MARK: - Helpers

    private func alphaPassScope() async throws -> (JavaTestRunScope, JavaTestMethod) {
        var found: (JavaTestClass, JavaTestMethod)?
        let ready = await waitUntil(seconds: 120) {
            false
        } orAsync: {
            let classes = await self.workspace.javaSupport.allTestClasses()
            guard let declaration = classes.first(where: { $0.gradleTaskPath == ":alpha:test" && $0.qualifiedName == "fixture.SameTest" }),
                  let method = declaration.methods.first(where: { $0.methodName == "pass" }) else { return false }
            found = (declaration, method)
            return true
        }
        XCTAssertTrue(ready, "fixture.SameTest was never discovered in :alpha:test")
        let (declaration, method) = try XCTUnwrap(found)
        return (.testMethod(method, taskPath: declaration.gradleTaskPath), method)
    }

    /// Waits for the debugger to stop in the test and returns the worker JVM's process id.
    private func stopAtTheBreakpointAndIdentifyTheWorker(line: Int) async throws -> String {
        let stopped = await waitUntil(seconds: 180) {
            if case .stopped(_, let stoppedLine, _) = self.workspace.debugger.java.state { return stoppedLine == line }
            return false
        }
        XCTAssertTrue(stopped, "never stopped at the breakpoint: \(workspace.debugger.java.state)")
        guard case .stopped(let file, let stoppedLine, _) = workspace.debugger.java.state else { throw CancellationError() }
        XCTAssertEqual(file.lastPathComponent, "SameTest.java")
        XCTAssertEqual(stoppedLine, line)
        XCTAssertEqual(workspace.debugger.java.attachOutput, .gradle)
        return try await debuggedWorkerPID()
    }

    /// The test worker JVM that is waiting under the debugger: the `GradleWorkerMain` process started
    /// with the JDWP agent. (The debugger's evaluator only knows classes the program has loaded, so
    /// the pid is read from the process table instead.)
    private func debuggedWorkerPID() async throws -> String {
        var request = SubprocessRequest(executable: "/bin/ps", arguments: ["-axo", "pid=,command="])
        request.timeout = .seconds(20)
        let result = try await SubprocessRunner.run(request)
        let workers = result.stdout.text.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, fields[1].hasSuffix("/bin/java"),
                  line.contains("agentlib:jdwp"), line.contains("GradleWorkerMain") else { return nil }
            return String(fields[0])
        }
        XCTAssertEqual(workers.count, 1, "expected one debugged test worker, found \(workers)")
        return try XCTUnwrap(workers.first)
    }

    private func finishedSummary(after previous: UUID?) async throws -> GradleTestHistory.Summary {
        let finished = await waitUntil(seconds: 180) {
            guard let summary = self.workspace.testResults.gradle.summary, summary.id != previous else { return false }
            return summary.state != .running && !self.workspace.gradle.isBusy && !self.workspace.javaRun.gradleTestLaunchPending
        }
        XCTAssertTrue(finished, "the run never settled")
        return try XCTUnwrap(workspace.testResults.gradle.summary)
    }

    private func coverageSnapshot(differentFrom previous: String?) async throws -> IDECoverageSnapshot {
        let built = await waitUntil(seconds: 240) {
            if let failure = self.workspace.coverage.failureMessage { XCTFail("coverage failed: \(failure)") }
            return self.workspace.coverage.failureMessage != nil
                || (self.workspace.coverage.snapshot.map { $0.runID != previous } ?? false)
        }
        XCTAssertTrue(built, "no new coverage report")
        return try XCTUnwrap(workspace.coverage.snapshot)
    }

    private func assertGreeterIsPartlyCovered() throws {
        let classes = workspace.coverage.packageRows.flatMap(\.classes)
        let greeter = try XCTUnwrap(classes.first { $0.displayName == "Greeter" || $0.binaryName.hasSuffix("Greeter") },
                                    "Greeter is missing from the Coverage panel: \(classes.map(\.binaryName))")
        let percent = try XCTUnwrap(greeter.linePercent)
        XCTAssertGreaterThan(percent, 0)
        XCTAssertLessThan(percent, 100, "greet(true) and unused() were never called")
    }

    private func modificationDate(_ url: URL) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    private func size(of url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }

    private func waitUntil(
        seconds: Double, _ condition: @MainActor () -> Bool, orAsync asyncCondition: (() async -> Bool)? = nil
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            if let asyncCondition, await asyncCondition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    /// Downloads the pinned agent and CLI when `build/` does not already hold them (`fetch.sh` checks
    /// the SHA-256 and does nothing once the jars match).
    nonisolated private static func ensureJaCoCoJars() throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Umbra/Tools/JaCoCo/fetch.sh")
        var request = SubprocessRequest(executable: "/bin/bash", arguments: [script.path])
        request.timeout = .seconds(180)
        let result = try SubprocessRunner.runBlocking(request)
        guard result.exit.succeeded else {
            struct FetchFailed: Error, CustomStringConvertible { var description: String }
            throw FetchFailed(description: "JaCoCo fetch.sh failed: \(result.stderr.text)")
        }
    }
}
