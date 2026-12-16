import AgentKit
import Foundation
import GitIntelligence
import SwiftUI
import XCTest

@testable import Umbra

/// The harness-5 worktree manifest: only Umbra-created paths are ever removed.
final class IDEAgentWorktreeStoreTests: XCTestCase {
    private var directory: URL!
    private var repo: URL!
    private var store: IDEAgentWorktreeStore!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-worktrees-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        directory = base.appendingPathComponent("store", isDirectory: true)
        repo = base.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.email", "t@example.com")
        try git("config", "user.name", "T")
        try git("config", "commit.gpgsign", "false")
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git("add", "a.txt")
        try git("commit", "-q", "-m", "base")
        store = IDEAgentWorktreeStore(directory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = repo
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(bytes: data, encoding: .utf8) ?? "")
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    private func repository() async -> GitRepository? {
        await GitRepository.discover(from: repo)
    }

    func testBranchNameIsSluggedAndSuffixedWhenTaken() {
        XCTAssertEqual(
            IDEAgentWorktreeStore.branchName(for: "Fix the login crash!", taken: []), "fix-the-login-crash")
        XCTAssertEqual(
            IDEAgentWorktreeStore.branchName(for: "Fix the login crash!", taken: ["fix-the-login-crash"]),
            "fix-the-login-crash-2")
        XCTAssertEqual(IDEAgentWorktreeStore.branchName(for: "!!!", taken: []), "worktree")
    }

    func testCreateRegistersAndDiscardRemovesOnlyThatWorktree() async throws {
        let discovered = await self.repository()
        let repository = try XCTUnwrap(discovered)
        let (path, branch) = try await store.create(repository: repository, title: "My Feature")
        XCTAssertEqual(branch, "my-feature")
        XCTAssertTrue(store.contains(path: path.path))
        XCTAssertFalse(store.contains(path: repo.path), "the main tree is never in the manifest")

        // The chat's root would be the worktree while the main tree stays clean.
        try "two\n".write(to: path.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("b.txt").path))

        // A dirty worktree is refused, never forced away.
        do {
            _ = try await store.discard(repository: repository, path: path.path)
            XCTFail("Expected a dirty worktree to be refused")
        } catch {
            XCTAssertTrue(store.contains(path: path.path), "a refused discard keeps the manifest entry")
        }
        try FileManager.default.removeItem(at: path.appendingPathComponent("b.txt"))

        let report = try await store.discard(repository: repository, path: path.path)
        XCTAssertTrue(report.contains("my-feature"), report)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertFalse(store.contains(path: path.path))
        let branches = try await repository.branches().filter { $0.kind == .localBranch }.map(\.name)
        XCTAssertFalse(branches.contains("my-feature"))
        // The main tree is untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("a.txt").path))
    }

    func testDiscardRefusesPathsOutsideTheManifest() async throws {
        let discovered = await self.repository()
        let repository = try XCTUnwrap(discovered)
        do {
            _ = try await store.discard(repository: repository, path: repo.path)
            XCTFail("Expected the main tree to be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not a worktree Umbra created"))
        }
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-a-worktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        do {
            _ = try await store.discard(repository: repository, path: elsewhere.path)
            XCTFail("Expected an unmanifested path to be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not a worktree Umbra created"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path), "refused paths are never deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("a.txt").path))
    }
}

extension IDEAgentWorktreeStoreTests {
    @MainActor
    private func controller(_ host: CommandHost) -> IDEAgentController {
        let settings = IDEAgentSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                        keyStore: IDEAgentMemoryKeyStore())
        settings.acceptDisclosure()
        let agent = IDEAgentController(settings: settings, store: SessionStore(directory: directory.appendingPathComponent("history")))
        agent.worktreeStore = store
        agent.attach(host: host)
        return agent
    }

    @MainActor
    private func waitForBatch(_ agent: IDEAgentController) async throws {
        for _ in 0..<500 where agent.workers.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(agent.workers.busy)
    }

    @MainActor
    func testWorkersEditIdenticalPathsInSeparateCheckoutsAndPersistBase() async throws {
        let host = CommandHost(root: repo)
        let original = repo.appendingPathComponent("a.txt")
        host.unsaved[original.path] = "unsaved"
        try "dirty".write(to: original, atomically: true, encoding: .utf8)
        let head = try git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = controller(host)
        defer { agent.teardown() }
        let parent = agent.selected.conversationID
        let names = ["first", "second"]
        agent.choiceClientFactory = { _, choice in
            MockLLMClient(turns: [
                .toolCalls((id: "r", name: "read_file", arguments: #"{"path":"a.txt"}"#)),
                .toolCalls((id: "e", name: "edit_file",
                            arguments: #"{"path":"a.txt","old_string":"one","new_string":"\#(choice.model)"}"#)),
                .text("Report from " + choice.model)
            ])
        }
        agent.workers.start(names.map { name in
            .init(prompt: "Edit file", choice: .init(provider: agent.settings.provider, model: name), writes: true)
        }, limit: 2, agent: agent)
        try await waitForBatch(agent)
        let chats = agent.conversations.dropFirst()
        XCTAssertEqual(chats.count, 2)
        XCTAssertEqual(Set(chats.compactMap { $0.delegation?.branch }).count, 2)
        for (chat, name) in zip(chats, names) {
            let path = try XCTUnwrap(chat.rootOverride)
            XCTAssertTrue(store.contains(path: path.path))
            XCTAssertEqual(try String(contentsOf: path.appendingPathComponent("a.txt"), encoding: .utf8), name + "\n")
            XCTAssertTrue(chat.entries.contains { $0.text == "Report from " + name })
            XCTAssertEqual(chat.delegation?.revision, head)
            XCTAssertEqual(chat.delegation?.parentID, parent)
            let history = SessionStore(directory: directory.appendingPathComponent("history"))
            let snapshot = try XCTUnwrap(history.load(chat.conversationID, projectRoot: repo.path))
            let restored = agent.addConversation(selecting: false)
            restored.load(snapshot)
            XCTAssertEqual(restored.delegation, chat.delegation)
            XCTAssertEqual(restored.rootOverride?.path, path.path)
        }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "dirty")
        XCTAssertEqual(host.unsaved[original.path], "unsaved")
    }

    @MainActor
    func testWorkerLimitAndPendingCancellationWithReadOnlyTools() async throws {
        let host = CommandHost(root: repo)
        let agent = controller(host)
        defer { agent.teardown() }
        var clients: [MockLLMClient] = []
        agent.choiceClientFactory = { _, _ in
            var turn = MockTurn.text("Research")
            turn.delayPerEvent = .milliseconds(150)
            let client = MockLLMClient(turns: [turn])
            clients.append(client)
            return client
        }
        agent.workers.start((1...3).map { index in
            .init(prompt: "Inspect \(index)", choice: agent.settings.currentChoice)
        }, limit: 2, agent: agent)
        for _ in 0..<100 where agent.workers.running < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(agent.workers.running, 2)
        XCTAssertEqual(agent.workers.pending.count, 1)
        agent.workers.cancelPending()
        try await waitForBatch(agent)
        XCTAssertEqual(clients.count, 2)
        for client in clients {
            XCTAssertEqual(client.requests.first?.tools.map(\.name), ["read_file", "list_dir", "glob", "grep"])
        }
        XCTAssertTrue(store.records().isEmpty)
    }

    @MainActor
    func testWorkerCheckoutFailureNeverSendsToMainProject() async throws {
        let host = CommandHost(root: repo)
        let agent = controller(host)
        defer { agent.teardown() }
        agent.worktreeStore = IDEAgentWorktreeStore(directory: repo.appendingPathComponent("a.txt"))
        agent.choiceClientFactory = { _, _ in
            XCTFail("No model should start")
            return MockLLMClient(turns: [])
        }
        agent.workers.start([.init(prompt: "Edit", choice: agent.settings.currentChoice, writes: true)], limit: 1, agent: agent)
        try await waitForBatch(agent)
        XCTAssertEqual(agent.selected.entries.last?.kind, .error)
        XCTAssertEqual(try git("status", "--porcelain"), "")
    }
}

extension IDEAgentWorktreeStoreTests {
    @MainActor
    private func makeReview() async throws -> IDEAgentWorkerReview {
        let discovered = await GitRepository.discover(from: repo)
        let repoGit = try XCTUnwrap(discovered)
        let base = try git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let tree = try await store.create(repository: repoGit, title: "review", startPoint: base)
        return IDEAgentWorkerReview(project: repo, checkout: tree.path, branch: tree.branch, base: base,
                                    store: store, runner: SystemGitRunner())
    }

    @MainActor
    private func preview(_ review: IDEAgentWorkerReview, _ scope: IDEAgentWorkerReview.Scope = .combined,
                         path: String = "a.txt") async throws -> IDEAgentWorkerReview.Preview {
        let snapshot = try await review.load(scope)
        let file = try XCTUnwrap(snapshot.files.first { $0.path == path })
        return try await review.preview(file, in: snapshot, unsaved: [])
    }

    @MainActor
    private func refused(_ body: () async throws -> Void, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected the worker action to be blocked", line: line)
        } catch {}
    }

    @MainActor
    func testWorkerReviewSeparatesCommitsAndEditsAndProtectsUnmergedHistory() async throws {
        let review = try await makeReview()
        let file = review.checkout.appendingPathComponent("a.txt")
        try "committed\n".write(to: file, atomically: true, encoding: .utf8)
        try git("-C", review.checkout.path, "commit", "-qam", "worker")
        try "pending\n".write(to: file, atomically: true, encoding: .utf8)
        let committed = try await preview(review, .committed)
        XCTAssertTrue((String(bytes: committed.patch, encoding: .utf8) ?? "").contains("+committed"))
        let pending = try await preview(review, .pending)
        XCTAssertTrue((String(bytes: pending.patch, encoding: .utf8) ?? "").contains("-committed"))
        let combined = try await preview(review)
        XCTAssertTrue((String(bytes: combined.patch, encoding: .utf8) ?? "").contains("-one"))
        try await review.perform(combined) { [] }
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("a.txt"), encoding: .utf8), "pending\n")
        XCTAssertEqual(try git("diff", "--cached"), "")
        try await review.perform(pending) { [] }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "committed\n")
        await refused { _ = try await review.cleanup { [] } }
        XCTAssertTrue(store.contains(path: review.checkout.path))
        XCTAssertEqual(try git("show", review.branch + ":a.txt"), "committed\n")
    }

    @MainActor
    func testWorkerReviewConflictsRecheckBothSidesIncludingStagedAndUnsaved() async throws {
        let review = try await makeReview()
        let src = review.checkout.appendingPathComponent("a.txt")
        let dest = repo.appendingPathComponent("a.txt")
        try "worker".write(to: src, atomically: true, encoding: .utf8)
        let initial = try await preview(review)
        XCTAssertNil(initial.conflict)
        await refused { try await review.perform(initial) { [dest.path] } }
        try "local".write(to: dest, atomically: true, encoding: .utf8)
        await refused { try await review.perform(initial) { [] } }
        let dirty = try await preview(review)
        XCTAssertNotNil(dirty.conflict)
        try git("add", "a.txt")
        try "one\n".write(to: dest, atomically: true, encoding: .utf8)
        await refused { try await review.perform(initial) { [] } }
        XCTAssertEqual(try git("show", ":a.txt"), "local")
        try git("restore", "--staged", "a.txt")
        try "updated".write(to: src, atomically: true, encoding: .utf8)
        await refused { try await review.perform(initial) { [] } }
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "one\n")
        try git("-C", review.checkout.path, "add", "a.txt")
        let staged = try await preview(review, .pending)
        XCTAssertNotNil(staged.discardBlock)
        await refused { try await review.perform(staged) { [] } }
        XCTAssertEqual(try git("-C", review.checkout.path, "show", ":a.txt"), "updated")
    }

    @MainActor
    func testWorkerReviewRenameDeletionUntrackedAndSafeCleanup() async throws {
        let review = try await makeReview()
        let fm = FileManager.default
        let old = review.checkout.appendingPathComponent("a.txt")
        let new = review.checkout.appendingPathComponent("renamed file.txt")
        try fm.moveItem(at: old, to: new)
        let renamed = try await preview(review, path: new.lastPathComponent)
        XCTAssertEqual(renamed.file.oldPath, "a.txt")
        try await review.perform(renamed) { [] }
        XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent("a.txt").path))
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent(new.lastPathComponent), encoding: .utf8), "one\n")
        let undo = try await preview(review, .pending, path: new.lastPathComponent)
        try await review.perform(undo) { [] }
        XCTAssertTrue(fm.fileExists(atPath: old.path))
        let added = review.checkout.appendingPathComponent("sub/new.txt")
        try fm.createDirectory(at: added.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "added".write(to: added, atomically: true, encoding: .utf8)
        await refused { _ = try await review.cleanup { [] } }
        let create = try await preview(review, path: "sub/new.txt")
        try await review.perform(create) { [] }
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("sub/new.txt"), encoding: .utf8), "added")
        let discard = try await preview(review, .pending, path: "sub/new.txt")
        try await review.perform(discard) { [] }
        await refused { _ = try await review.cleanup { [old.path] } }
        _ = try await review.cleanup { [] }
        XCTAssertFalse(fm.fileExists(atPath: review.checkout.path))
        XCTAssertFalse(store.contains(path: review.checkout.path))
    }

    @MainActor
    func testWorkerReviewDeletionAndOverlappingWriters() async throws {
        let first = try await makeReview()
        let second = try await makeReview()
        try FileManager.default.removeItem(at: first.checkout.appendingPathComponent("a.txt"))
        try "second".write(to: second.checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let deletion = try await preview(first)
        let edit = try await preview(second)
        try await first.perform(deletion) { [] }
        await refused { try await second.perform(edit) { [] } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("a.txt").path))
        XCTAssertEqual(try String(contentsOf: second.checkout.appendingPathComponent("a.txt"), encoding: .utf8), "second")
    }
}
extension IDEAgentWorktreeStoreTests {
    @MainActor
    func testWorkerReviewKeepsIgnoredFilesAndArchivesOnlyAfterSuccessfulCleanup() async throws {
        try "*.local\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try git("add", ".gitignore")
        try git("commit", "-qm", "ignore local files")
        let review = try await makeReview()
        let ignored = review.checkout.appendingPathComponent("notes.local")
        try "keep".write(to: ignored, atomically: true, encoding: .utf8)
        await refused { _ = try await review.cleanup { [] } }
        XCTAssertEqual(try String(contentsOf: ignored, encoding: .utf8), "keep")
        try FileManager.default.removeItem(at: ignored)
        let host = CommandHost(root: repo)
        let agent = controller(host)
        defer { agent.teardown() }
        let chat = agent.selected
        chat.rootOverride = review.checkout
        chat.delegation = .init(batchID: UUID(), parentID: UUID(), branch: review.branch, revision: review.base)
        chat.archiveWorker(try await review.cleanup { [] })
        XCTAssertNil(chat.effectiveRoot)
        chat.draft = "Follow up"
        XCTAssertFalse(chat.canSend)
        XCTAssertNil(chat.rootOverride)
    }
    @MainActor
    func testWorkerReviewSheet() async throws {
        let review = try await makeReview()
        try "two\n".write(to: review.checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let host = CommandHost(root: repo)
        let agent = controller(host)
        defer { agent.teardown() }
        let chat = agent.selected
        chat.customTitle = "Worker · Update the example"
        chat.rootOverride = review.checkout
        let view = IDEAgentWorkerReviewSheet(agent: agent, chat: chat, review: review)
            .background(IDEAppearance.ColorToken.window)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let content = NSHostingView(rootView: view)
        content.frame = NSRect(x: 0, y: 0, width: 810, height: 540)
        let window = NSWindow(contentRect: content.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(1))
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(content.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("worker-review.png"))
    }
}
