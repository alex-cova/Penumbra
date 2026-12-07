import Foundation
import GitIntelligence
import Synchronization
import Testing
@testable import Umbra

private final class ScriptedRemotes: GitRunning {
    private struct State {
        var output: String?
        var reads = 0
    }

    private let state: Mutex<State>

    init(_ output: String?) { state = Mutex(State(output: output)) }

    var reads: Int { state.withLock { $0.reads } }

    func set(_ output: String?) { state.withLock { $0.output = output } }

    func run(
        _ arguments: [String], in directory: URL, stdin: Data?, environment: [String: String]?,
        onProgress: GitProgressHandler?
    ) async throws -> GitOutput {
        let output = state.withLock { state -> String? in
            state.reads += 1
            return state.output
        }
        guard let output else { throw GitError.invalidRequest("Unreadable config") }
        return GitOutput(stdout: Data(output.utf8), stderr: "")
    }

    static func lines(_ remotes: [(String, String)]) -> String {
        remotes.map { "\($0.0)\thttps://github.com/\($0.1).git (fetch)" }.joined(separator: "\n")
    }
}

extension GitHubTests {
    @MainActor struct Discovery {
        private func model(_ runner: ScriptedRemotes) -> IDEGitHubWorkspaceModel {
            let model = IDEGitHubWorkspaceModel()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            model.updateRepository(.init(root: root, runner: runner), upstream: "origin/main")
            return model
        }

        @Test func aConfigWriteKeepsTheChosenRemote() async throws {
            let runner = ScriptedRemotes(ScriptedRemotes.lines([("origin", "a/one"), ("fork", "b/two")]))
            let model = model(runner)
            model.activate()
            try await GitHubFixtures.waitUntil { !model.discovering }
            model.selectRemote("fork")

            runner.set(ScriptedRemotes.lines([("origin", "a/one"), ("fork", "b/two"), ("more", "c/three")]))
            model.noteGitConfigChanged()
            try await GitHubFixtures.waitUntil { model.remotes.count == 3 }
            #expect(model.selectedRemote == "fork")

            runner.set(ScriptedRemotes.lines([("origin", "a/one")]))
            model.noteGitConfigChanged()
            try await GitHubFixtures.waitUntil { model.remotes.count == 1 }
            #expect(model.selectedRemote == "origin")
        }

        @Test func aHiddenPaneReadsNothingUntilShown() async throws {
            let runner = ScriptedRemotes(ScriptedRemotes.lines([("origin", "a/one")]))
            let model = model(runner)
            model.noteGitConfigChanged()
            model.noteGitConfigChanged()
            try await Task.sleep(for: .milliseconds(30))
            #expect(runner.reads == 0)
            model.activate()
            try await GitHubFixtures.waitUntil { !model.discovering }
            #expect(runner.reads == 1)
        }

        @Test func aFailedReadIsNotReportedAsNoRemotes() async throws {
            let model = model(ScriptedRemotes(nil))
            model.activate()
            try await GitHubFixtures.waitUntil { !model.discovering }
            #expect(model.remoteReadFailed)
            #expect(model.remotes.isEmpty)
        }

        @Test func aLinkedWorktreeReportsTheSharedConfig() async throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: base) }
            let common = base.appendingPathComponent("main/.git", isDirectory: true)
            let linked = common.appendingPathComponent("worktrees/topic", isDirectory: true)
            let tree = base.appendingPathComponent("topic", isDirectory: true)
            for directory in [linked, tree] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("../..\n".utf8).write(to: linked.appendingPathComponent("commondir"))
            try Data("one".utf8).write(to: common.appendingPathComponent("config"))

            let watcher = IDEProjectWatcher()
            defer { watcher.stop() }
            var configChanged = false
            watcher.onBatch = [{ if $0.gitConfigChanged { configChanged = true } }]
            watcher.setRoot(tree)
            watcher.setGitDirectory(linked)
            // FSEvents needs a moment before a new stream reports writes.
            try await Task.sleep(for: .seconds(1))
            try Data("two".utf8).write(to: common.appendingPathComponent("config"))
            try await GitHubFixtures.waitUntil { configChanged }
        }
    }
}
