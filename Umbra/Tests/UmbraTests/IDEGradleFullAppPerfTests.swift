import Foundation
import JavaIntelligence
import SubprocessKit
import XCTest
@testable import Umbra

/// Full-app measurement of a real Gradle test run (real `IDEWorkspace`, wrapper, JDK and fixture), kept
/// apart from the hosted 1,200-result fixture numbers. Gated on `UMBRA_GRADLE_PERF_REPORT=<json path>`
/// plus the offline fixture variables of `IDEGradleInstrumentedRerunTests`. Measures, per run:
/// launch → first row visible, launch → settled, the longest main-actor stall while it ran (a 5 ms
/// heartbeat), result expansion latency, and the resident size of Umbra, the Gradle client, the
/// daemon and the test workers, sampled separately every 100 ms (peak per role).
@MainActor
final class IDEGradleFullAppPerfTests: XCTestCase {
    func testFullAppRunMatrix() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let report = environment["UMBRA_GRADLE_PERF_REPORT"],
              let fixture = environment["PENUMBRA_GRADLE_FIXTURE"] ?? environment["PENUMBRA_GRADLE_WRAPPER_FIXTURE"],
              let jdkPath = environment["PENUMBRA_GRADLE_FIXTURE_JDK"] else {
            throw XCTSkip("Set UMBRA_GRADLE_PERF_REPORT and the offline Gradle fixture variables.")
        }
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let root = URL(filePath: fixture).resolvingSymlinksInPath()
        let saved = environment["GRADLE_USER_HOME"]
        setenv("GRADLE_USER_HOME", root.appendingPathComponent("gradle-home").path, 1)
        defer { if let saved { setenv("GRADLE_USER_HOME", saved, 1) } else { unsetenv("GRADLE_USER_HOME") } }
        let known = Set(await GradleTestHistory.shared.list(root: root).map(\.id))
        IDESharedServices.shared.gradleTrust.setTrusted(true, for: root)
        let workspace = IDEWorkspace()
        defer {
            workspace.teardown()
            Task { for s in await GradleTestHistory.shared.list(root: root) where !known.contains(s.id) {
                try? FileManager.default.removeItem(at: GradleTestHistory.shared.directory(for: s.id)) } }
        }
        let jdk = try XCTUnwrap(JDKLocator().installation(atUserSelected: URL(filePath: jdkPath)))
        workspace.javaSupport.jdk.chooseAsDefault(jdk)
        workspace.bootstrap()
        workspace.openProjectFolder(root)
        try await until(180) { workspace.gradle.model?.subprojects.contains { $0.path == ":alpha" } == true }
        var test: JavaTestClass?
        try await until(120, async: {
            test = await workspace.javaSupport.allTestClasses().first { $0.gradleTaskPath == ":alpha:test" && $0.qualifiedName == "fixture.SameTest" }
            return test != nil
        })
        let declaration = try XCTUnwrap(test)
        let method = try XCTUnwrap(declaration.methods.first { $0.methodName == "pass" })
        let scope = JavaTestRunScope.testMethod(method, taskPath: declaration.gradleTaskPath)

        var runs: [[String: Any]] = []
        for index in 0..<5 {
            let before = workspace.testResults.gradle.summary?.id
            let peaks = PeakSampler()
            peaks.start()
            let heartbeat = Heartbeat()
            heartbeat.start()
            let clock = ContinuousClock()
            let start = clock.now
            if index == 0 { workspace.javaRun.runTests(scope: scope, title: "SameTest.pass", instrumentation: .none) }
            else { workspace.javaRun.retryGradleTests(.complete) }
            var firstRow: Duration?
            try await until(180) {
                if firstRow == nil, workspace.testResults.gradle.summary?.id != before, !workspace.testResults.gradle.rows.isEmpty { firstRow = clock.now - start }
                guard let s = workspace.testResults.gradle.summary, s.id != before else { return false }
                return s.state != .running && !workspace.gradle.isBusy
            }
            let settled = clock.now - start
            heartbeat.stop(); peaks.stop()
            // Expansion latency: collapse then expand the first group and wait for the projection.
            var expansion = 0.0
            let store = workspace.testResults.gradle
            if let group = store.rows.first(where: { $0.hasChildren }) {
                let full = store.rows.count
                let t0 = clock.now
                store.collapsed.insert(group.id)
                try await until(5) { store.rows.count < full }
                store.collapsed.remove(group.id)
                try await until(5) { store.rows.count == full }
                expansion = seconds(clock.now - t0)
            }
            runs.append([
                "run": index, "kind": index == 0 ? "first" : "rerun",
                "firstRowSeconds": firstRow.map(seconds) ?? -1, "settledSeconds": seconds(settled),
                "maxMainActorStallSeconds": heartbeat.maxGap, "expansionSeconds": expansion,
                "peakRSSMiB": peaks.peaks
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: ["fixture": "wrapper fixture :alpha SameTest.pass", "runs": runs], options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(filePath: report))
    }

    private func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }

    private func until(_ limit: Double, _ cond: @MainActor () -> Bool = { false }, async asyncCond: (() async -> Bool)? = nil) async throws {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if cond() { return }
            if let asyncCond, await asyncCond() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out")
    }

    @MainActor final class Heartbeat {
        private var task: Task<Void, Never>?
        private(set) var maxGap = 0.0
        func start() {
            task = Task { @MainActor in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                    let now = ContinuousClock.now
                    let d = now - last
                    maxGap = max(maxGap, Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
                    last = now
                }
            }
        }
        func stop() { task?.cancel() }
    }

    /// Peak resident size per role from `ps`, sampled off the main actor.
    final class PeakSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        private var values: [String: Double] = [:]
        var peaks: [String: Double] { lock.lock(); defer { lock.unlock() }; return values }
        func start() {
            let me = ProcessInfo.processInfo.processIdentifier
            Thread.detachNewThread { [self] in
                while true {
                    lock.lock(); let go = running; lock.unlock()
                    if !go { return }
                    let out = Self.ps()
                    for line in out.split(separator: "\n") {
                        let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                        guard f.count == 3, let pid = Int32(f[0]), let kb = Double(f[1]) else { continue }
                        let cmd = String(f[2])
                        var role: String?
                        if pid == me { role = "umbra" }
                        else if cmd.contains("GradleDaemon") { role = "daemon" }
                        else if cmd.contains("GradleWrapperMain") || cmd.contains("gradle-launcher") { role = "client" }
                        else if cmd.contains("GradleWorkerMain") { role = "worker" }
                        if let role { lock.lock(); values[role] = max(values[role] ?? 0, kb / 1024); lock.unlock() }
                    }
                    usleep(100_000)
                }
            }
        }
        func stop() { lock.lock(); running = false; lock.unlock() }
        private static func ps() -> String {
            let p = Process(); p.executableURL = URL(filePath: "/bin/ps"); p.arguments = ["-axo", "pid=,rss=,command="]
            let pipe = Pipe(); p.standardOutput = pipe
            try? p.run(); let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            return String(decoding: d, as: UTF8.self)
        }
    }
}
