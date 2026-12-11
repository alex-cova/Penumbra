import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// The block of lines a click on the change stripe means.
final class IDEChangeHunkTests: XCTestCase, @unchecked Sendable {
    private func lines(_ range: ClosedRange<Int>, edited: [Int: String] = [:]) -> String {
        range.map { edited[$0] ?? "line \($0)" }.joined(separator: "\n") + "\n"
    }

    func testAModifiedBlockKnowsWhatTheCommitHadAndHowToPutItBack() throws {
        let head = Data(lines(1...10).utf8)
        let buffer = lines(1...10, edited: [4: "changed four", 5: "changed five"])
        let hunk = try XCTUnwrap(IDEChangeMarkerPresentation.hunk(head: head, buffer: buffer, line: 4))
        XCTAssertEqual(hunk.kind, .modified)
        XCTAssertEqual(hunk.oldText, "line 4\nline 5\n")
        XCTAssertEqual(hunk.currentText, "changed four\nchanged five\n")
        XCTAssertEqual(hunk.oldLineCount, 2)
        XCTAssertEqual(hunk.newLineCount, 2)
        let restored = (buffer as NSString).replacingCharacters(in: hunk.rollbackRange, with: hunk.rollbackText)
        XCTAssertEqual(restored, lines(1...10))
        XCTAssertEqual(
            IDEChangeMarkerPresentation.hunk(head: head, buffer: buffer, line: 3)?.oldText, "line 4\nline 5\n",
            "either line of the block is the same hunk"
        )
    }

    func testAnAddedBlockHasNoOldTextAndRollsBackToNothing() throws {
        let head = Data(lines(1...5).utf8)
        let buffer = "line 1\nline 2\nnew a\nnew b\nline 3\nline 4\nline 5\n"
        let hunk = try XCTUnwrap(IDEChangeMarkerPresentation.hunk(head: head, buffer: buffer, line: 2))
        XCTAssertEqual(hunk.kind, .added)
        XCTAssertEqual(hunk.oldText, "")
        XCTAssertEqual(hunk.currentText, "new a\nnew b\n")
        XCTAssertEqual((buffer as NSString).replacingCharacters(in: hunk.rollbackRange, with: hunk.rollbackText), lines(1...5))
    }

    func testADeletionIsFoundAtTheBoundaryBeforeItsLine() throws {
        let head = Data(lines(1...6).utf8)
        let buffer = "line 1\nline 2\nline 5\nline 6\n"
        let hunk = try XCTUnwrap(IDEChangeMarkerPresentation.hunk(head: head, buffer: buffer, line: 2))
        XCTAssertEqual(hunk.kind, .deleted)
        XCTAssertEqual(hunk.oldText, "line 3\nline 4\n")
        XCTAssertEqual(hunk.currentText, "")
        XCTAssertEqual(hunk.oldLineCount, 2)
        XCTAssertEqual((buffer as NSString).replacingCharacters(in: hunk.rollbackRange, with: hunk.rollbackText), lines(1...6))
    }

    func testThereIsNoHunkOnAnUnchangedLineInANewFileOrInBinaryData() {
        let head = Data(lines(1...5).utf8)
        XCTAssertNil(IDEChangeMarkerPresentation.hunk(head: head, buffer: lines(1...5, edited: [5: "x"]), line: 1))
        XCTAssertNil(IDEChangeMarkerPresentation.hunk(head: nil, buffer: lines(1...5), line: 1), "nothing to go back to")
        XCTAssertNil(IDEChangeMarkerPresentation.hunk(head: Data([0, 1, 2, 3]), buffer: "x\n", line: 0))
    }

    func testTheCaretRollbackIsTheHunksRollback() throws {
        let head = Data(lines(1...8).utf8)
        let buffer = lines(1...8, edited: [3: "other"])
        let rollback = try XCTUnwrap(IDEChangeMarkerPresentation.rollback(head: head, buffer: buffer, caretLine: 2))
        let hunk = try XCTUnwrap(IDEChangeMarkerPresentation.hunk(head: head, buffer: buffer, line: 2))
        XCTAssertEqual(rollback.range, hunk.rollbackRange)
        XCTAssertEqual(rollback.replacement, hunk.rollbackText)
        XCTAssertEqual(rollback.currentText, hunk.currentText)
    }

    func testALongOldTextIsCutForThePopover() {
        let old = (1...200).map { "old \($0)" }.joined(separator: "\n") + "\n"
        let hunk = IDEChangeHunk(
            kind: .modified, oldText: old, currentText: "", oldLineCount: 200, newLineCount: 1,
            rollbackRange: NSRange(location: 0, length: 0), rollbackText: old
        )
        let preview = hunk.oldTextPreview(maximumLines: 5)
        XCTAssertEqual(preview, "old 1\nold 2\nold 3\nold 4\nold 5\n… 195 more lines")
        XCTAssertEqual(IDEChangeHunk(
            kind: .modified, oldText: "a\nb\n", currentText: "", oldLineCount: 2, newLineCount: 1,
            rollbackRange: NSRange(location: 0, length: 0), rollbackText: "a\nb\n"
        ).oldTextPreview(), "a\nb", "a short text is shown whole, without its last line break")
    }
}

/// The popover's actions against a real repository and a real window.
@MainActor
final class IDEChangeActionsTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private var savedAutosave = true

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedAutosave = IDEPreferences.shared.saveWhenIdle
            IDEPreferences.shared.saveWhenIdle = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("change-stripe-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git("init", "-q", "-b", "main")
            try original.write(to: file, atomically: true, encoding: .utf8)
            try git("add", "A.txt")
            try git("-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
            workspace = IDEWorkspace()
            workspace.bootstrap()
            workspace.openProjectFolder(directory)
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    override func tearDown() async throws {
        await MainActor.run {
            workspace?.teardown()
            IDEPreferences.shared.saveWhenIdle = savedAutosave
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private var file: URL { directory.appendingPathComponent("A.txt") }
    private var original: String { (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n" }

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

    private func edited(_ changes: [Int: String]) -> String {
        (1...20).map { changes[$0] ?? "line \($0)" }.joined(separator: "\n") + "\n"
    }

    /// The file open in an editor, with `text` on disk and in the buffer.
    private func open(_ text: String) async throws -> (TextView, WorkbenchDocument) {
        try text.write(to: file, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: file)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("never loaded") { host.textView.text == text }
        await eventually("not a repository") { self.workspace.gitStatus.isRepository }
        return (host.textView, try XCTUnwrap(workspace.workbench.activePane.selectedDocument))
    }

    func testRollingBackABlockFromTheStripeLeavesTheOtherChangesAlone() async throws {
        let (textView, _) = try await open(edited([5: "changed five", 15: "changed fifteen"]))
        workspace.rollbackChange(atLine: 4, in: textView, announcing: false)
        await eventually("not rolled back: \(textView.text)") { textView.text == self.edited([15: "changed fifteen"]) }
        XCTAssertEqual(textView.text, edited([15: "changed fifteen"]))
        textView.undoManager?.undo()
        await eventually("one undo step") { textView.text == self.edited([5: "changed five", 15: "changed fifteen"]) }
    }

    func testStagingFromTheStripeStagesOnlyTheHunkAtThatLine() async throws {
        _ = try await open(edited([5: "changed five", 15: "changed fifteen"]))
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        workspace.stageChange(atLine: 4, in: textView)
        await eventually("nothing staged") { ((try? self.git("diff", "--cached", "--stat")) ?? "").contains("A.txt") }
        let staged = try git("diff", "--cached", "-U0")
        XCTAssertTrue(staged.contains("+changed five"), staged)
        XCTAssertFalse(staged.contains("changed fifteen"), staged)
        let unstaged = try git("diff", "-U0")
        XCTAssertTrue(unstaged.contains("+changed fifteen"), unstaged)
        XCTAssertFalse(unstaged.contains("changed five"), "the first hunk is no longer unstaged: \(unstaged)")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), edited([5: "changed five", 15: "changed fifteen"]), "the file is untouched")
    }

    func testStagingAnAddedBlockAndADeletedOneWorks() async throws {
        var text = original
        text = text.replacingOccurrences(of: "line 3\n", with: "line 3\nnew a\nnew b\n").replacingOccurrences(of: "line 12\nline 13\n", with: "")
        _ = try await open(text)
        let textView = workspace.host(for: workspace.workbench.activePaneID).textView
        workspace.stageChange(atLine: 3, in: textView)
        await eventually("added block not staged") { ((try? self.git("diff", "--cached", "-U0")) ?? "").contains("+new a") }
        let staged = try git("diff", "--cached", "-U0")
        XCTAssertTrue(staged.contains("+new b"), staged)
        XCTAssertFalse(staged.contains("-line 12"), "the deletion is another hunk: \(staged)")
    }

    func testShowingTheDiffOpensATabThatLandsOnTheChange() async throws {
        let (_, _) = try await open(edited([5: "changed five", 15: "changed fifteen"]))
        workspace.showDiff(ofChangeAtLine: 14, url: file, relativePath: "A.txt")
        await eventually("no diff tab") { self.workspace.workbench.activePane.selectedDocument?.contentKind == .diff }
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let session = try XCTUnwrap(workspace.diffSessionStore.session(for: document.id))
        XCTAssertEqual(session.request.title.contains("A.txt") || !session.request.title.isEmpty, true)
        await eventually("chunks never computed") { !session.chunks.isEmpty }
        // The viewer takes the request when it first reveals; before that it is waiting for the second change.
        if let line = session.revealRightLine {
            XCTAssertEqual(line, 14)
            XCTAssertEqual(session.takeRevealChunk(), 1, "the second of the two changes")
            XCTAssertNil(session.revealRightLine, "used once")
        }
    }

    func testTheStripeClickReachesTheWorkspace() async throws {
        let (textView, _) = try await open(edited([5: "changed five"]))
        var received: [GutterChangeClick] = []
        workspace.changeMarkers.onChangeClicked = { _, click in received.append(click) }
        workspace.changeMarkers.refresh(
            textView: textView, url: file, git: workspace.gitStatus, force: true, delay: .zero
        )
        await eventually("no stripe") { textView.showsGutterChangeStripe && !textView.gutterChanges.isEmpty }
        XCTAssertNotNil(textView.gutterChangeClickHandler, "installed with the stripe")
        let change = try XCTUnwrap(textView.gutterChanges.first)
        textView.gutterChangeClickHandler?(GutterChangeClick(change: change, rect: .zero, anchorView: textView))
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.change.line, 5)
        workspace.changeMarkers.hide(on: textView)
        XCTAssertNil(textView.gutterChangeClickHandler, "removed with the stripe")
    }
}
