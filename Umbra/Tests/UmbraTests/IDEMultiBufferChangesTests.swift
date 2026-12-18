import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// Git changes as multibuffer hits: the pure mapping, and a real repository through a window.
final class IDEMultiBufferChangesTests: XCTestCase, @unchecked Sendable {
    private let url = URL(fileURLWithPath: "/project/A.txt")

    private func lines(_ range: ClosedRange<Int>, edited: [Int: String] = [:]) -> String {
        range.map { edited[$0] ?? "line \($0)" }.joined(separator: "\n") + "\n"
    }

    private func box(_ hit: IDEMultiBufferHit) -> [Int] { [hit.startLine, hit.endLine] }

    func testAModifiedBlockMarksItsLines() {
        let head = Data(lines(1...10).utf8)
        let hits = IDEMultiBufferChanges.hits(head: head, buffer: lines(1...10, edited: [4: "four", 5: "five"]), url: url)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.kind, .modified)
        XCTAssertEqual(box(hits[0]), [3, 4])
        XCTAssertEqual(hits.first?.url, url)
    }

    func testAnInsertionIsAddedAndADeletionMarksTheLineThatFollowsIt() {
        let head = Data(lines(1...6).utf8)
        let added = IDEMultiBufferChanges.hits(head: head, buffer: "line 1\nline 2\nnew a\nnew b\nline 3\nline 4\nline 5\nline 6\n", url: url)
        XCTAssertEqual(added.map(\.kind), [.added])
        XCTAssertEqual(box(added[0]), [2, 3])

        let deleted = IDEMultiBufferChanges.hits(head: head, buffer: "line 1\nline 2\nline 5\nline 6\n", url: url)
        XCTAssertEqual(deleted.map(\.kind), [.deleted])
        XCTAssertEqual(box(deleted[0]), [2, 2])

        let tail = IDEMultiBufferChanges.hits(head: head, buffer: lines(1...4), url: url)
        XCTAssertEqual(tail.map(\.kind), [.deleted])
        XCTAssertEqual(box(tail[0]), [3, 3], "the last line when the removed ones were the end")
    }

    func testSeveralChangesAreSeveralHits() {
        let head = Data(lines(1...20).utf8)
        let hits = IDEMultiBufferChanges.hits(head: head, buffer: lines(1...20, edited: [3: "x", 15: "y"]), url: url)
        XCTAssertEqual(hits.map(box), [[2, 2], [14, 14]])
    }

    func testANewFileShowsItsFirstLinesOnly() {
        let big = lines(1...500)
        let hits = IDEMultiBufferChanges.hits(head: nil, buffer: big, url: url)
        XCTAssertEqual(hits.map(\.kind), [.added])
        XCTAssertEqual(box(hits[0]), [0, IDEMultiBufferChanges.newFileLineLimit - 1])
        XCTAssertEqual(box(IDEMultiBufferChanges.hits(head: nil, buffer: "one\n", url: url)[0]), [0, 0])
        XCTAssertTrue(IDEMultiBufferChanges.hits(head: nil, buffer: "", url: url).isEmpty)
    }

    func testAHugeChangeMarksOnlyItsFirstLines() {
        let head = Data("keep\n".utf8)
        let hits = IDEMultiBufferChanges.hits(head: head, buffer: "keep\n" + lines(1...2000), url: url)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].endLine - hits[0].startLine + 1, IDEMultiBufferChanges.hitLineLimit)
    }

    func testBinaryDataAndUnchangedFilesHaveNoHits() {
        XCTAssertTrue(IDEMultiBufferChanges.hits(head: Data([0, 1, 2]), buffer: "x\n", url: url).isEmpty)
        XCTAssertTrue(IDEMultiBufferChanges.hits(head: Data("x\n".utf8), buffer: "x\u{0}\n", url: url).isEmpty)
        XCTAssertTrue(IDEMultiBufferChanges.hits(head: Data("same\n".utf8), buffer: "same\n", url: url).isEmpty)
    }

    func testTheHitsBecomeExcerptsWithTheirMarks() throws {
        let head = Data(lines(1...30).utf8)
        let buffer = lines(1...30, edited: [10: "ten", 11: "eleven", 25: "twenty five"])
        let hits = IDEMultiBufferChanges.hits(head: head, buffer: buffer, url: url)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits, context: 1) { _ in buffer }
        XCTAssertEqual(excerpts.map(\.startLine), [8, 23])
        XCTAssertEqual(excerpts[0].marks.map(\.kind), [.modified])
        let marked = excerpts[0].marks.map { (excerpts[0].text as NSString).substring(with: $0.range) }
        XCTAssertEqual(marked, ["ten\neleven"])
        XCTAssertEqual(IDEMultiBufferHit.Kind.added.rawValue, 4, "stored recipes hold the raw values")
    }
}

/// `Open Changes in Multibuffer` in a real repository.
@MainActor
final class IDEMultiBufferGitChangesTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!

    override func setUp() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("multibuffer-git-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try git("init", "-q")
        for name in ["A.txt", "B.txt"] {
            try numbered(20).write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try git("add", ".")
        try git("-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
        workspace = IDEWorkspace()
        workspace.bootstrap()
        workspace.openProjectFolder(directory)
        try await Task.sleep(for: .milliseconds(300))
    }

    override func tearDown() async throws {
        workspace?.teardown()
        IDEWorkspace.isSessionPersistenceEnabled = true
        try? FileManager.default.removeItem(at: directory)
    }

    private func numbered(_ count: Int, edited: [Int: String] = [:]) -> String {
        (1...count).map { edited[$0] ?? "line \($0)" }.joined(separator: "\n") + "\n"
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func eventually(_ message: String, seconds: Double = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(condition(), message)
    }

    private func changesTab() -> (WorkbenchDocument, IDEMultiBufferSession)? {
        for document in workspace.workbench.allDocuments() where document.contentKind == .multiBuffer {
            if let session = workspace.multiBuffers.session(for: document.id) { return (document, session) }
        }
        return nil
    }

    func testTheChangedFilesOpenAtTheirChangesAndReloadAsksGitAgain() async throws {
        try numbered(20, edited: [5: "five changed"]).write(to: directory.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        try "brand new\n".write(to: directory.appendingPathComponent("C.txt"), atomically: true, encoding: .utf8)
        await eventually("git has not seen the changes") { self.workspace.gitStatus.changes.count == 2 }

        workspace.openChangesInMultiBuffer()
        await eventually("no multibuffer") { self.changesTab() != nil }
        let (document, session) = try XCTUnwrap(changesTab())
        XCTAssertEqual(document.displayName, "Changes (2 files)")
        XCTAssertEqual(session.excerpts.map { $0.url.lastPathComponent }, ["A.txt", "C.txt"])
        XCTAssertEqual(session.excerpts[0].marks.map(\.kind), [.modified])
        XCTAssertEqual(session.excerpts[1].marks.map(\.kind), [.added])
        XCTAssertNotNil(session.requery)

        // B changes too: asking again finds it.
        try numbered(20, edited: [9: "nine changed"]).write(to: directory.appendingPathComponent("B.txt"), atomically: true, encoding: .utf8)
        await eventually("git has not seen B") { self.workspace.gitStatus.changes.count == 3 }
        let again = await workspace.gitChangeHits()
        XCTAssertEqual(again.fileCount, 3)
        XCTAssertEqual(Set(again.hits.map { $0.url.lastPathComponent }), ["A.txt", "B.txt", "C.txt"])
    }
}
