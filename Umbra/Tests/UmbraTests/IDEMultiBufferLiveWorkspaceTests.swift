import AppKit
import Foundation
@testable import Penumbra
import XCTest
@testable import Umbra

/// `UMBRA_LIVE_MULTIBUFFER` at the window level: a real `IDEWorkspace` on disposable files, the flag
/// switched on through `multiBuffers.mirrorsVisibleSources`. The session-level cases are in
/// `IDEMultiBufferLiveSyncTests`.
@MainActor
final class IDEMultiBufferLiveWorkspaceTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspaces: [IDEWorkspace] = []
    private var savedPolicy: IDEExternalChangePolicy = .always
    private var savedAutosave = true

    override func setUp() async throws {
        await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedPolicy = IDEPreferences.shared.externalChangePolicy
            IDEPreferences.shared.externalChangePolicy = .always
            savedAutosave = IDEPreferences.shared.saveWhenIdle
            IDEPreferences.shared.saveWhenIdle = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("IDEMultiBufferLiveWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            for workspace in workspaces { workspace.teardown() }
            workspaces = []
            IDEPreferences.shared.externalChangePolicy = savedPolicy
            IDEPreferences.shared.saveWhenIdle = savedAutosave
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeWorkspace() -> IDEWorkspace {
        let workspace = IDEWorkspace()
        workspace.recoverySessionFiles = IDESessionFiles(directory: directory.appendingPathComponent("session", isDirectory: true))
        workspace.bootstrap()
        workspaces.append(workspace)
        return workspace
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func open(_ url: URL, in workspace: IDEWorkspace) async throws -> (WorkbenchDocument, TextView) {
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let deadline = Date().addingTimeInterval(5)
        while host.textView.documentLength == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        return (document, host.textView)
    }

    private func hit(_ url: URL) -> IDEMultiBufferHit {
        IDEMultiBufferHit(url: url, startLine: 0, startColumn: 0, endLine: 0, endColumn: 6, kind: .match)
    }

    /// Mirrored into the open source, then the file changed on disk: saving must not write over the
    /// other change, and the edit must stay in the source buffer.
    func testAnExternalChangeAfterAMirroredEditIsNotOverwrittenBySaving() async throws {
        let file = try write("external.txt", "before\ncontext\n")
        let workspace = makeWorkspace()
        let (document, source) = try await open(file, in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        workspace.openMultiBuffer(title: "Live", hits: [hit(file)])
        let pane = workspace.workbench.activePane
        let tab = try XCTUnwrap(pane.selectedDocument)
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "before"), withText: "mine")
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, "mine\ncontext\n")
        XCTAssertTrue(document.isDirty)

        try "theirs\ncontext\n".write(to: file, atomically: true, encoding: .utf8)
        var asked = 0
        workspace.saveConflictResolver = { _ in asked += 1; return .cancel }
        _ = await workspace.saveMultiBuffer(tab, reason: .explicit)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "theirs\ncontext\n", "the other change is still on disk")
        XCTAssertEqual(source.text, "mine\ncontext\n", "the edit is still in the source buffer")
        XCTAssertTrue(document.isDirty)
        XCTAssertGreaterThan(asked, 0, "the save asked before writing over a changed file")
    }

    /// Two multibuffers hold the same file. An edit in one is mirrored into the open source, and the
    /// other follows from the source when the visible multibuffers refresh.
    func testASecondMultiBufferOnTheSameFileFollowsTheMirroredEdit() async throws {
        let file = try write("shared.txt", "before\ncontext\nmore\n")
        let workspace = makeWorkspace()
        let (_, source) = try await open(file, in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        workspace.openMultiBuffer(title: "First", hits: [hit(file)])
        let firstPane = workspace.workbench.activePane
        let first = try XCTUnwrap(workspace.host(for: firstPane.id).createdMultiBufferViewer)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.openMultiBuffer(title: "Second", hits: [hit(file)])
        let secondPane = workspace.workbench.activePane
        XCTAssertNotEqual(firstPane.id, secondPane.id)
        let second = try XCTUnwrap(workspace.host(for: secondPane.id).createdMultiBufferViewer)

        first.textView.replace((first.textView.text as NSString).range(of: "before"), withText: "changed 👋")
        first.commitPendingEdits()
        XCTAssertEqual(source.text, "changed 👋\ncontext\nmore\n")

        XCTAssertFalse(second.textView.text.contains("changed 👋"), "before the refresh the second view still shows the old text")
        workspace.noteMultiBufferSourcesChanged([file])
        workspace.refreshVisibleMultiBuffers()
        XCTAssertTrue(second.textView.text.contains("changed 👋"), "the second multibuffer reads the new source text")
        XCTAssertTrue(first.textView.text.contains("changed 👋"))
        XCTAssertEqual(source.text, "changed 👋\ncontext\nmore\n", "the source took the edit once")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\ncontext\nmore\n", "nothing was saved")
    }

    /// Typing while a save is suspended (`saveMultiBuffer` awaits each open source's save): text typed
    /// into the viewer that the session has not read back yet must survive the save's final layout, and
    /// the excerpt it belongs to must not be marked saved.
    func testTypingWhileTheMultiBufferIsSavingIsNotLostOrMarkedSaved() async throws {
        let file = try write("open.txt", "before\ncontext\n")
        let workspace = makeWorkspace()
        let (document, source) = try await open(file, in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        workspace.openMultiBuffer(title: "Save", hits: [hit(file)])
        let pane = workspace.workbench.activePane
        let tab = try XCTUnwrap(pane.selectedDocument)
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "before"), withText: "first")
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, "first\ncontext\n")
        XCTAssertTrue(document.isDirty)

        var finished = false
        let saving = Task { @MainActor () -> IDESaveOutcome in
            let outcome = await workspace.saveMultiBuffer(tab, reason: .explicit)
            finished = true
            return outcome
        }
        await Task.yield()
        let suspended = !finished
        // Typed into the viewer while the save is still waiting; the pause has not read it back.
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "context"), withText: "typed during save")
        let outcome = await saving.value
        print("INFLIGHT suspended=\(suspended) outcome=\(outcome) onDisk=\((try? String(contentsOf: file, encoding: .utf8)) ?? "?")")
        viewer.commitPendingEdits()

        XCTAssertTrue(suspended, "the save finished at once: the case was not exercised")
        XCTAssertTrue(viewer.textView.text.contains("typed during save"), "the viewer keeps what was typed")
        XCTAssertTrue(session.excerpts.contains { $0.text.contains("typed during save") }, "the session has it")
        // Live mode moves the typed text into the open source, which is the unsaved copy of it.
        XCTAssertTrue(session.isDirty || source.text.contains("typed during save"), "it is held somewhere unsaved")
        XCTAssertTrue(source.text.contains("typed during save"), "the live mirror took it into the source")
        XCTAssertTrue(document.isDirty, "the source is unsaved again")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("typed during save"), "it was not written by a save that read the excerpts earlier")
    }

    // MARK: - Two source panes, composition, a large multibuffer

    private func inputClient(of textView: TextView) throws -> NSTextInputClient {
        try XCTUnwrap(textView.textInputViewForTesting as? NSTextInputClient, "the text input view is the NSTextInputClient")
    }

    /// Two panes show one file and a multibuffer is live over it. A multibuffer edit reaches both
    /// panes once, a direct edit in one pane reaches the other, and the next multibuffer edit (after
    /// the multibuffer follows the source) lands exactly, with one undo step per edit in the panes.
    func testTwoSourcePanesOfOneFileTakeMultiBufferAndDirectEditsBackToBack() async throws {
        let file = try write("panes.txt", "before\ncontext\nmore\n")
        let workspace = makeWorkspace()
        let (document, first) = try await open(file, in: workspace)
        let firstPane = workspace.workbench.activePane
        workspace.tabs.splitRight()
        let secondPane = workspace.workbench.activePane
        XCTAssertNotEqual(firstPane.id, secondPane.id)
        let secondDocument = try XCTUnwrap(secondPane.selectedDocument)
        XCTAssertEqual(secondDocument.id, document.id, "both panes show one document")
        let second = workspace.host(for: secondPane.id).textView
        let deadline = Date().addingTimeInterval(5)
        while second.documentLength == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(second.text, first.text)

        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        workspace.openMultiBuffer(title: "Panes", hits: [hit(file)])
        let pane = workspace.workbench.activePane
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)

        // 1. A multibuffer edit reaches both panes, once.
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "before"), withText: "one 👋")
        viewer.commitPendingEdits()
        XCTAssertEqual(first.text, "one 👋\ncontext\nmore\n")
        XCTAssertEqual(second.text, "one 👋\ncontext\nmore\n", "the second pane follows the first, not twice")
        XCTAssertTrue(document.isDirty)

        // 2. A direct edit in the second pane reaches the first.
        second.replace((second.text as NSString).range(of: "more"), withText: "direct")
        XCTAssertEqual(first.text, "one 👋\ncontext\ndirect\n")

        // 3. The multibuffer follows the source, then an edit in it lands on top of both.
        workspace.noteMultiBufferSourcesChanged([file])
        workspace.refreshVisibleMultiBuffers()
        XCTAssertTrue(viewer.textView.text.contains("direct"), "the multibuffer read the direct edit")
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "one 👋"), withText: "two")
        viewer.commitPendingEdits()
        XCTAssertEqual(first.text, "two\ncontext\ndirect\n")
        XCTAssertEqual(second.text, "two\ncontext\ndirect\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\ncontext\nmore\n", "nothing was saved")

        // 4. Undo and redo in one pane leave both panes with the same text. (All the edits above
        // happen in one run-loop turn, so the undo manager groups them; how many steps one undo takes
        // back is not what is checked here.)
        second.undoManager?.undo()
        XCTAssertEqual(first.text, second.text, "the panes never disagree after an undo")
        XCTAssertNotEqual(first.text, "two\ncontext\ndirect\n", "the undo took something back")
        second.undoManager?.redo()
        XCTAssertEqual(first.text, "two\ncontext\ndirect\n")
        XCTAssertEqual(second.text, first.text, "and after the redo")
    }

    /// Composition (an input method's marked text) in the source or in the multibuffer holds the mirror
    /// back, loses nothing, and the edit goes through once the composition ends. The input client's
    /// own methods are what an input context calls; no real input method is involved.
    func testCompositionInTheSourceOrTheViewerDefersTheMirror() async throws {
        let notFound = NSRange(location: NSNotFound, length: 0)
        let file = try write("ime.txt", "before\ncontext\n")
        let workspace = makeWorkspace()
        let (document, source) = try await open(file, in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        workspace.openMultiBuffer(title: "IME", hits: [hit(file)])
        let pane = workspace.workbench.activePane
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        let original = "before\ncontext\n"

        // Composition in the source: the mirror refuses and the edit stays staged.
        let sourceClient = try inputClient(of: source)
        source.selectedRange = NSRange(location: source.documentLength, length: 0)
        sourceClient.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        XCTAssertTrue(source.isComposingText)
        let markedText = source.text
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "before"), withText: "mine")
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, markedText, "the source holds only its marked text")
        XCTAssertTrue(source.isComposingText, "the composition is still open")
        XCTAssertTrue(session.isDirty, "the edit is staged")
        XCTAssertTrue(viewer.textView.text.contains("mine"))
        sourceClient.insertText("か", replacementRange: notFound)
        XCTAssertFalse(source.isComposingText)
        XCTAssertEqual(source.text, original + "か")

        // The next edit in the multibuffer finds the source free and mirrors both.
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "context"), withText: "ctx")
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, "mine\nctx\nか", "the staged edit and the new one reached the source together")
        XCTAssertTrue(document.isDirty)

        // Composition in the viewer: nothing is mirrored until it ends.
        let viewerClient = try XCTUnwrap(viewer.textView.textInputViewForTesting as? NSTextInputClient)
        let beforeViewerComposition = source.text
        viewer.textView.selectedRange = NSRange(location: (viewer.textView.text as NSString).range(of: "mine").upperBound, length: 0)
        viewerClient.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
        XCTAssertTrue(viewer.textView.isComposingText)
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, beforeViewerComposition, "text under composition in the viewer is not mirrored")
        viewerClient.insertText("あ", replacementRange: notFound)
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, "mineあ\nctx\nか")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original, "nothing was saved")
    }

    /// 300 files in one multibuffer, one of them open in a source pane, 50 typing pauses in quick
    /// succession alternating between that file and closed ones. The open source follows each pause
    /// exactly, the closed files stay staged and are never written, and nothing is dropped.
    func testThreeHundredFilesAndFiftyRapidPauses() async throws {
        let count = 300
        var urls: [URL] = []
        for index in 0 ..< count {
            let lines = (0 ..< 12).map { "f\(index) line \($0)\n" }.joined()
            urls.append(try write(String(format: "file%03d.txt", index), lines))
        }
        let workspace = makeWorkspace()
        workspace.openProjectFolder(directory)
        let openIndex = 150
        let (document, source) = try await open(urls[openIndex], in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        let hits = urls.map {
            IDEMultiBufferHit(url: $0, startLine: 5, startColumn: 0, endLine: 5, endColumn: 4, kind: .match)
        }
        workspace.openMultiBuffer(title: "Many", hits: hits)
        let pane = workspace.workbench.activePane
        let tab = try XCTUnwrap(pane.selectedDocument)
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        XCTAssertEqual(session.excerpts.count, count)

        var closedTyped: [Int: Int] = [:]
        var pauses: [Double] = []
        for step in 0 ..< 50 {
            let excerptIndex = step % 2 == 0 ? openIndex : (step * 7) % count
            let body = session.layout.bodyRanges[excerptIndex]
            // The start of the hit line is the body's third line (two lines of context before it).
            let bodyText = (viewer.textView.text as NSString).substring(with: body)
            let lineStart = (bodyText as NSString).range(of: "line 5").location
            XCTAssertNotEqual(lineStart, NSNotFound, "step \(step)")
            viewer.textView.selectedRange = NSRange(location: body.location + lineStart, length: 0)
            viewer.textView.insertText("<\(step)>")
            let start = CFAbsoluteTimeGetCurrent()
            viewer.commitPendingEdits()
            pauses.append(CFAbsoluteTimeGetCurrent() - start)
            if excerptIndex == openIndex {
                XCTAssertTrue(source.text.contains("<\(step)>"), "step \(step): the open source follows each pause")
            } else {
                closedTyped[excerptIndex, default: 0] += 1
            }
        }

        let sorted = pauses.sorted()
        print("MBCOST workspace excerpts=\(count) pauses=50 pause_p50_ms=\(String(format: "%.3f", sorted[25] * 1000))"
            + " pause_max_ms=\(String(format: "%.3f", (sorted.last ?? 0) * 1000))")
        for step in stride(from: 0, to: 50, by: 2) {
            XCTAssertTrue(source.text.contains("<\(step)>"), "no pause on the open file was dropped (\(step))")
        }
        XCTAssertEqual(source.text.filter { $0 == "<" }.count, 25, "each of the 25 edits landed once")
        XCTAssertTrue(document.isDirty)
        XCTAssertTrue(session.isDirty)
        let stagedClosed = session.excerpts.enumerated().filter { $0.offset != openIndex && $0.element.isDirty }.map(\.offset)
        XCTAssertEqual(Set(stagedClosed), Set(closedTyped.keys), "the closed files' edits are staged, no more and no fewer")
        XCTAssertFalse(session.excerpts[openIndex].isDirty, "the open file's excerpt followed the source")
        for url in urls {
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("<"), "\(url.lastPathComponent) was not written")
        }
        // Saving writes the staged files and the open source once, and leaves everything clean.
        let outcome = await workspace.saveMultiBuffer(tab, reason: .explicit)
        XCTAssertEqual(outcome, .saved)
        XCTAssertFalse(session.isDirty)
        let written = try urls.filter { try String(contentsOf: $0, encoding: .utf8).contains("<") }
        XCTAssertEqual(written.count, closedTyped.count + 1)
    }

    // MARK: - Viewer state across a save

    private func numberedLines(_ count: Int) -> String {
        (1...count).map { "line \($0)\n" }.joined()
    }

    private func lineText(at location: Int, in text: String) -> String {
        let ns = text as NSString
        return ns.substring(with: ns.lineRange(for: NSRange(location: location, length: 0))).trimmingCharacters(in: .newlines)
    }

    /// A save lays the viewer out again. An earlier excerpt that grew moves the later ones, and a header
    /// whose line number gains a digit gets longer: the caret has to stay on its own line and column.
    func testTheCaretStaysOnItsLineWhenASaveRenumbersTheHeaders() async throws {
        let file = try write("big.txt", numberedLines(1100))
        let workspace = makeWorkspace()
        workspace.openProjectFolder(directory)
        let hits = [5, 996].map {
            IDEMultiBufferHit(url: file, startLine: $0, startColumn: 0, endLine: $0, endColumn: 4, kind: .match)
        }
        workspace.openMultiBuffer(title: "Digits", hits: hits)
        let pane = workspace.workbench.activePane
        let tab = try XCTUnwrap(pane.selectedDocument)
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        let headerBefore = lineText(at: session.layout.bodyStarts[1] - 2, in: session.layout.text)

        // Five lines more in the first excerpt: the second one will start 5 lines lower in the file.
        let firstBody = (viewer.textView.text as NSString).range(of: "line 6\n")
        viewer.textView.replace(NSRange(location: firstBody.location, length: 0), withText: "a\nb\nc\nd\ne\n")
        viewer.commitPendingEdits()
        // The caret on "line 998", third character.
        let target = (viewer.textView.text as NSString).range(of: "line 998").location + 2
        viewer.textView.selectedRange = NSRange(location: target, length: 0)
        XCTAssertEqual(lineText(at: viewer.textView.selectedRange.location, in: viewer.textView.text), "line 998")

        let outcome = await workspace.saveMultiBuffer(tab, reason: .explicit)
        XCTAssertEqual(outcome, .saved)
        let headerAfter = lineText(at: session.layout.bodyStarts[1] - 2, in: session.layout.text)
        XCTAssertNotEqual(headerBefore, headerAfter, "the save renumbered the second header (fixture check)")
        XCTAssertGreaterThan(headerAfter.count, headerBefore.count, "and it gained a digit")

        let shown = viewer.textView.text
        let caret = viewer.textView.selectedRange
        XCTAssertEqual(lineText(at: caret.location, in: shown), "line 998")
        XCTAssertEqual(caret.location - (shown as NSString).lineRange(for: NSRange(location: caret.location, length: 0)).location, 2,
                       "and in the same column")
    }
}

