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

    func testRemovedBlocksPreserveHEADLinesAndStayOutsideEditableText() throws {
        let buffer = "keep\nnext\n"
        let head = Data("gone 👋\r\nkeep\r\nnext\r\nlast\r\n".utf8)
        let hits = IDEMultiBufferChanges.hits(head: head, buffer: buffer, url: url)
        let removed = hits.compactMap(\.removal)
        XCTAssertEqual(removed.map(\.headLines), [0..<1, 3..<4])
        XCTAssertEqual(removed.map(\.preview), ["gone 👋", "last"])
        XCTAssertEqual(removed.map(\.anchor), [0, 1])
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits) { _ in buffer }
        XCTAssertEqual(excerpts.map(\.text), [buffer])
    }

    func testEmptyFileUsesBoundedReadOnlyDiff() throws {
        let head = Data(lines(1...500).utf8)
        let hit = try XCTUnwrap(IDEMultiBufferChanges.hits(head: head, buffer: "", url: url).first)
        let removed = try XCTUnwrap(hit.removal)
        XCTAssertEqual(removed.headLines, 0..<500)
        XCTAssertTrue(removed.isTruncated)
        XCTAssertFalse(removed.preview.contains("line 401"))
        XCTAssertFalse(removed.diff.isRightEditable)
        XCTAssertNil(removed.diff.indexAction)
        XCTAssertTrue(IDEMultiBufferBuilder.excerpts(for: [hit]) { _ in "" }.isEmpty)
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

    // MARK: - Staged scope

    private func staged(
        head: String?, index: String?, working: String
    ) -> [IDEMultiBufferHit] {
        IDEMultiBufferChanges.stagedHits(head: head.map { Data($0.utf8) }, index: index.map { Data($0.utf8) }, buffer: working, url: url)
    }

    func testOnlyTheStagedHunkIsMarkedNotTheUnstagedOne() {
        let head = lines(1...20)
        let index = lines(1...20, edited: [5: "five staged"])
        let working = lines(1...20, edited: [5: "five staged", 15: "fifteen unstaged"])
        let hits = staged(head: head, index: index, working: working)
        XCTAssertEqual(hits.map(\.kind), [.modified])
        XCTAssertEqual(box(hits[0]), [4, 4])
        XCTAssertEqual(IDEMultiBufferChanges.hits(head: Data(head.utf8), buffer: working, url: url).count, 2, "the all-changes scope shows both")
    }

    func testAStagedHunkIsFoundWhereTheWorkingFileMovedIt() {
        let head = lines(1...20)
        let index = lines(1...20, edited: [5: "five staged"])
        // Three unstaged lines were added above it: the staged line is now line 8.
        let working = "a\nb\nc\n" + index
        XCTAssertEqual(staged(head: head, index: index, working: working).map(box), [[7, 7]])
    }

    func testAStagedHunkTheWorkingTreeRewroteMarksTheBlockThatReplacedIt() {
        let head = lines(1...20)
        let index = lines(1...20, edited: [5: "five staged"])
        let working = lines(1...20, edited: [5: "five again", 6: "and six too"])
        let hits = staged(head: head, index: index, working: working)
        XCTAssertEqual(hits.map(\.kind), [.modified])
        XCTAssertEqual(box(hits[0]), [4, 5], "the lines that replaced the staged one")
    }

    func testAStagedAdditionTheWorkingTreeRemovedMarksTheLineThatFollows() {
        let head = lines(1...10)
        let index = "line 1\nline 2\nnew a\nnew b\n" + lines(3...10)
        let working = lines(1...10)
        let hits = staged(head: head, index: index, working: working)
        XCTAssertEqual(hits.map(\.kind), [.added])
        XCTAssertEqual(box(hits[0]), [2, 2], "one line, where the removed ones were")
    }

    func testAStagedDeletionKeepsTheHEADLinesAndAnchorsInTheWorkingFile() throws {
        let head = lines(1...10)
        let index = "line 1\nline 2\nline 3\nline 6\nline 7\nline 8\nline 9\nline 10\n"
        let working = "top\n" + index
        let hits = staged(head: head, index: index, working: working)
        XCTAssertEqual(hits.map(\.kind), [.deleted])
        let removal = try XCTUnwrap(hits[0].removal)
        XCTAssertEqual(removal.headLines, 3 ..< 5)
        XCTAssertEqual(removal.preview, "line 4\nline 5")
        XCTAssertEqual(hits[0].startLine, 4, "the line that followed the removal, one lower after the line added above")
    }

    func testNewAndRemovedFilesAndAnUnchangedIndex() throws {
        XCTAssertEqual(staged(head: nil, index: "a\nb\n", working: "a\nb\nc\n").map(\.kind), [.added])
        let removed = staged(head: lines(1...3), index: nil, working: "")
        XCTAssertEqual(removed.map(\.kind), [.deleted])
        XCTAssertEqual(removed.first?.removal?.hasNoBody, true)
        XCTAssertTrue(staged(head: lines(1...5), index: lines(1...5), working: lines(1...5, edited: [2: "unstaged only"])).isEmpty)
        XCTAssertTrue(IDEMultiBufferChanges.stagedHits(head: Data([0, 1, 2]), index: Data([0, 1]), buffer: "x", url: url).isEmpty)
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

    func testDeletedFileOpensReadOnlyComparisonWithoutRecreatingIt() async throws {
        let file = directory.appendingPathComponent("A.txt")
        try FileManager.default.removeItem(at: file)
        await eventually("missing delete status") { self.workspace.gitStatus.changes.count == 1 }
        let result = await workspace.gitChangeHits()
        let removal = try XCTUnwrap(result.hits.first?.removal)
        XCTAssertEqual(removal.revisionPath, "A.txt")
        XCTAssertEqual(removal.headLines, 0..<20)
        XCTAssertFalse(removal.diff.isRightEditable)
        workspace.openChangesInMultiBuffer()
        await eventually("missing review tab") {
            self.workspace.workbench.allDocuments().contains { $0.contentKind == .diff }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testReviewAndSelectAllSkipDeletedLines() throws {
        let file = directory.appendingPathComponent("A.txt")
        let source = "keep\nnext\ninserted\nend\n"
        let head = Data("gone\nkeep\nnext\nend\n".utf8)
        let hits = IDEMultiBufferChanges.hits(head: head, buffer: source, url: file)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits) { _ in source }
        let session = IDEMultiBufferSession(title: "Changes", projectRoot: directory, excerpts: excerpts)
        session.removals = hits.compactMap(\.removal)
        let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        viewer.show(session, preferences: IDEPreferences.shared)
        viewer.toggleReview()
        viewer.layoutSubtreeIfNeeded()
        let preview = try XCTUnwrap(viewer.subviews.flatMap(\.subviews).compactMap {
            ($0 as? NSScrollView)?.documentView as? NSTextView
        }.first { $0.string == "gone" })
        XCTAssertFalse(preview.isEditable)
        XCTAssertTrue(preview.isSelectable)
        viewer.selectAllHits()
        XCTAssertEqual(viewer.textView.selectedRanges, [(viewer.textView.text as NSString).range(of: "inserted")])
        XCTAssertFalse(viewer.textView.text.contains("gone"))
        XCTAssertFalse(session.isDirty)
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
    func testStagedScopeOpensOnlyWhatIsStagedAndAtItsWorkingLines() async throws {
        // A: one change staged, another left unstaged. B: unstaged only. C: staged as a new file.
        try numbered(20, edited: [5: "five staged"]).write(to: directory.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        try "brand new\n".write(to: directory.appendingPathComponent("C.txt"), atomically: true, encoding: .utf8)
        try git("add", "A.txt", "C.txt")
        try numbered(20, edited: [5: "five staged", 15: "fifteen unstaged"]).write(to: directory.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        try numbered(20, edited: [9: "nine unstaged"]).write(to: directory.appendingPathComponent("B.txt"), atomically: true, encoding: .utf8)
        await eventually("git has not seen the changes") { self.workspace.gitStatus.changes.count == 3 }

        workspace.openChangesInMultiBuffer(scope: .staged)
        await eventually("no multibuffer") { self.changesTab() != nil }
        let (document, session) = try XCTUnwrap(changesTab())
        XCTAssertEqual(document.displayName, "Staged Changes (2 files)")
        XCTAssertEqual(session.excerpts.map { $0.url.lastPathComponent }, ["A.txt", "C.txt"], "B has nothing staged")
        let marked = session.excerpts[0].marks.map { (session.excerpts[0].text as NSString).substring(with: $0.range) }
        XCTAssertEqual(marked, ["five staged"], "only the staged hunk, not line 15")
        XCTAssertNotNil(session.requery, "Reload asks git again with the same scope")

        // Staging B's change brings it in on the next ask; the scope is kept.
        try git("add", "B.txt")
        await eventually("git has not seen B staged") { self.workspace.gitStatus.changes.first { $0.relativePath == "B.txt" }?.staged != nil }
        let again = await workspace.gitChangeHits(scope: .staged)
        XCTAssertEqual(again.fileCount, 3)
        XCTAssertEqual(Set(again.hits.map { $0.url.lastPathComponent }), ["A.txt", "B.txt", "C.txt"])
    }

    func testStagedScopeWithNothingStagedOpensNoTab() async throws {
        try numbered(20, edited: [5: "unstaged"]).write(to: directory.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        await eventually("git has not seen the change") { self.workspace.gitStatus.changes.count == 1 }
        let result = await workspace.gitChangeHits(scope: .staged)
        XCTAssertTrue(result.hits.isEmpty)
        XCTAssertEqual(result.fileCount, 0)
    }
}
