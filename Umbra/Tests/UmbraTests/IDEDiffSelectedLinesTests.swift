import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

/// Stage Selected Lines and Unstage Selected Lines, through a real diff session and a real index.
@MainActor
final class IDEDiffSelectedLinesTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        let directory: URL = try await MainActor.run {
            try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("diff-lines-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.directory = directory
            return directory
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@e.com"],
                     ["config", "commit.gpgsign", "false"], ["config", "core.autocrlf", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        await MainActor.run { if let directory { try? FileManager.default.removeItem(at: directory) } }
    }

    private func git(_ args: [String]) async throws -> String {
        try await runner.run(args, in: directory).text
    }

    private func loadedModel() async throws -> IDEGitStatusModel {
        let model = IDEGitStatusModel()
        model.setRoot(directory)
        let deadline = Date().addingTimeInterval(10)
        while model.workspaceSnapshot == nil, Date() < deadline { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertNotNil(model.workspaceSnapshot)
        return model
    }

    private func readySession(_ model: IDEGitStatusModel, staged: Bool) async throws -> IDEDiffSession {
        let request = IDEDiffRequest.change(
            path: directory.appendingPathComponent("f.txt").path, relativePath: "f.txt", staged: staged, isNew: false
        )
        let session = IDEDiffSession(
            request: request, siblings: [], settings: IDEDiffSettings(), settingsPrefix: "test-\(UUID().uuidString)"
        )
        session.loadContent = { await model.diffContent($0) }
        session.indexBlobID = { await model.indexBlobID(relativePath: $0) }
        session.applyIndexPatch = { await model.applyHunk($0) }
        session.reload()
        let deadline = Date().addingTimeInterval(10)
        while session.state != .ready || session.chunks.isEmpty {
            if Date() > deadline { XCTFail("diff not ready: \(session.state)"); break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return session
    }

    private func waitUntilIdle(_ session: IDEDiffSession) async throws {
        try await Task.sleep(nanoseconds: 30_000_000)
        let deadline = Date().addingTimeInterval(10)
        while session.isBusy, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testStagingTwoLinesOfAThreeLineChangeAndUnstagingOneAgain() async throws {
        try "a\nb\nc\nd\n".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try await git(["add", "f.txt"])
        _ = try await git(["commit", "-qm", "base"])
        let work = "a\nB\nC\nD\nd\n"
        try work.write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)

        let model = try await loadedModel()
        let session = try await readySession(model, staged: false)
        XCTAssertEqual(session.chunks.count, 1)
        let chunk = session.chunks[0]
        XCTAssertEqual(Array(chunk.left), [1, 2])
        XCTAssertEqual(Array(chunk.right), [1, 2, 3])

        // Stage the right lines B and D (0-based 1 and 3), not C.
        session.applySelectedLines(left: [], right: [1, 3])
        try await waitUntilIdle(session)
        XCTAssertNil(session.message)
        let staged = try await git(["show", ":f.txt"])
        XCTAssertEqual(staged, "a\nb\nc\nB\nD\nd\n")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("f.txt"), encoding: .utf8), work)

        // The staged side now shows `b c` → `b c B D`. Unstage D alone.
        let model2 = try await loadedModel()
        let stagedSession = try await readySession(model2, staged: true)
        let added = stagedSession.chunks[0].right
        XCTAssertEqual(added.count, 2, "the two lines added to the index")
        stagedSession.applySelectedLines(left: [], right: [added.upperBound - 1])
        try await waitUntilIdle(stagedSession)
        XCTAssertNil(stagedSession.message)
        let afterUnstage = try await git(["show", ":f.txt"])
        XCTAssertEqual(afterUnstage, "a\nb\nc\nB\nd\n")
    }

    func testASelectionSpanningTwoChangesIsRefusedWithoutTouchingTheIndex() async throws {
        try "1\n2\n3\n4\n5\n".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try await git(["add", "f.txt"])
        _ = try await git(["commit", "-qm", "base"])
        try "1\nX\n3\nY\n5\n".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let model = try await loadedModel()
        let session = try await readySession(model, staged: false)
        XCTAssertEqual(session.chunks.count, 2)
        session.applySelectedLines(left: [], right: [1, 3])
        XCTAssertTrue(session.message?.contains("2 changes") == true, session.message ?? "nil")
        let index = try await git(["show", ":f.txt"])
        XCTAssertEqual(index, "1\n2\n3\n4\n5\n")
    }

    func testASelectionOutsideEveryChangeSaysSo() async throws {
        try "1\n2\n3\n".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try await git(["add", "f.txt"])
        _ = try await git(["commit", "-qm", "base"])
        try "1\nX\n3\n".write(to: directory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let model = try await loadedModel()
        let session = try await readySession(model, staged: false)
        session.applySelectedLines(left: [0], right: [0])
        XCTAssertEqual(session.message, "Select lines inside a change first.")
    }

    func testUnifiedRowsMapToTheTextsLines() {
        let left = IDEDiffText("a\nb\nc\n")
        let right = IDEDiffText("a\nB\nX\nc\n")
        let chunks = IDEDiffComputer.chunks(left: left, right: right, whitespace: .none, highlight: .none)
        let layout = IDEDiffUnifiedLayout(left: left, right: right, chunks: chunks)
        // Rows: a, -b, +B, +X, c
        XCTAssertEqual(layout.kinds, [.unchanged, .deleted, .inserted, .inserted, .unchanged, .unchanged])
        let both = layout.sourceLines(ofRows: [0, 1, 3])
        XCTAssertEqual(both.left, [1])
        XCTAssertEqual(both.right, [2])
        let none = layout.sourceLines(ofRows: [0, 4, 99])
        XCTAssertTrue(none.left.isEmpty && none.right.isEmpty)
    }
}
