import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// Unsaved buffers survive a window that never got to save: one workspace edits disposable files and
/// journals them, a second one restores the stored session from the same folder, as the next launch
/// would. The first is not saved or closed through the normal path (as after a crash or a kill).
/// Audit: `docs/audit/core-editor/evidence/app-workspace-recovery-probe.swift` recorded the old loss.
@MainActor
final class IDERecoveryWorkspaceTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var sessionFiles: IDESessionFiles!
    private var workspaces: [IDEWorkspace] = []
    private var savedPolicy: IDEExternalChangePolicy = .always
    private var savedAutosave = true

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedPolicy = IDEPreferences.shared.externalChangePolicy
            IDEPreferences.shared.externalChangePolicy = .always
            savedAutosave = IDEPreferences.shared.saveWhenIdle
            IDEPreferences.shared.saveWhenIdle = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("IDERecoveryWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            sessionFiles = IDESessionFiles(directory: directory.appendingPathComponent("session", isDirectory: true))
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

    // MARK: Helpers

    private func makeWorkspace() -> IDEWorkspace {
        let workspace = IDEWorkspace()
        workspace.recoverySessionFiles = sessionFiles
        workspace.bootstrap()
        workspaces.append(workspace)
        return workspace
    }

    private func write(_ name: String, _ text: String, encoding: String.Encoding = .utf8) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try XCTUnwrap(text.data(using: encoding)).write(to: url)
        return url
    }

    private func open(_ url: URL, in workspace: IDEWorkspace) async throws -> (WorkbenchDocument, TextView) {
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("the editor never showed \(url.lastPathComponent)") { host.textView.documentLength > 0 }
        try await Task.sleep(for: .milliseconds(200))
        return (document, host.textView)
    }

    private func edit(_ textView: TextView, _ range: NSRange, _ text: String, document: WorkbenchDocument) {
        textView.replace(range, withText: text)
        document.isDirty = true
    }

    private func eventually(_ message: String, seconds: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), message)
    }

    /// The text a restored tab shows once it is selected in its pane.
    private func shownText(of document: WorkbenchDocument, in workspace: IDEWorkspace) async throws -> (String, NSRange) {
        let pane = try XCTUnwrap(workspace.workbench.panes.first { $0.documents.contains { $0 === document } })
        workspace.selectTab(document.id, in: pane.id)
        let host = workspace.host(for: pane.id)
        await eventually("the restored tab never loaded") { host.loadedDocumentID == document.id }
        return (host.textView.text, host.textView.selectedRange)
    }

    /// Journals `workspace`, stores its session, and stops it without saving or closing, as a kill would.
    private func crash(_ workspace: IDEWorkspace) async throws -> IDEWindowSession {
        let flushed = await workspace.recoveryJournal.flush()
        XCTAssertTrue(flushed)
        let session = workspace.makeSession()
        try sessionFiles.saveWindows([session])
        workspace.recoveryJournal.stop()
        return try XCTUnwrap(sessionFiles.loadWindows().first)
    }

    // MARK: Tests

    func testLiveMultiBufferKeepsClosedFilesStagedAndFollowsSourceEdits() async throws {
        let file = try write("visible.txt", "before\n")
        let closed = try write("closed.txt", "other\n")
        let workspace = makeWorkspace()
        let (document, source) = try await open(file, in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = false
        let hits = [file, closed].map {
            IDEMultiBufferHit(url: $0, startLine: 0, startColumn: 0, endLine: 0, endColumn: 1, kind: .match)
        }
        workspace.openMultiBuffer(title: "Mixed", hits: hits)
        let pane = workspace.workbench.activePane
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        func replace(_ old: String, with new: String) {
            viewer.textView.replace((viewer.textView.text as NSString).range(of: old), withText: new)
            viewer.commitPendingEdits()
        }
        replace("before", with: "staged")
        XCTAssertEqual(source.text, "before\n")
        XCTAssertFalse(document.isDirty)
        XCTAssertTrue(session.linkedSources.isEmpty)
        viewer.textView.undoOverride?.undo()
        workspace.multiBuffers.mirrorsVisibleSources = true
        replace("other", with: "pending")
        replace("before", with: "mirrored")
        XCTAssertEqual(source.text, "mirrored\n")
        XCTAssertEqual(session.excerpts.filter(\.isDirty).map(\.url), [closed.standardizedFileURL])
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), "other\n")
        XCTAssertEqual(Set(workspace.recoveryCandidates().map { $0.manifest.documentID }), [document.id, session.id])
        edit(source, NSRange(location: 0, length: 8), "from source", document: document)
        workspace.noteMultiBufferSourcesChanged([file])
        workspace.refreshVisibleMultiBuffers()
        XCTAssertTrue(viewer.textView.text.contains("from source"))
        XCTAssertTrue(viewer.textView.text.contains("pending"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\n")
    }

    func testLiveMultilineEditRenumbersHeadersAndPreservesSelections() async throws {
        let original = (1...15).map { "item \($0)\n" }.joined()
        let file = try write("moving.txt", original)
        let workspace = makeWorkspace()
        let (_, source) = try await open(file, in: workspace)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        let hits = [1, 10].map {
            IDEMultiBufferHit(url: file, startLine: $0, startColumn: 0, endLine: $0, endColumn: 1, kind: .match)
        }
        workspace.openMultiBuffer(title: "Moving", hits: hits)
        let pane = workspace.workbench.activePane
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        let editor = viewer.textView
        XCTAssertTrue(editor.text.contains("moving.txt:9\n"))
        editor.replace((editor.text as NSString).range(of: "item 2"), withText: "new 👋\nitem 2")
        let selected = ["item 3", "item 11"]
        editor.selectedRanges = selected.map { (editor.text as NSString).range(of: $0) }
        viewer.commitPendingEdits()
        let expected = original.replacingOccurrences(of: "item 2", with: "new 👋\nitem 2")
        XCTAssertEqual(source.text, expected)
        XCTAssertEqual(editor.text, session.layout.text)
        XCTAssertTrue(editor.text.contains("moving.txt:10\n"))
        XCTAssertEqual(editor.selectedRanges.compactMap { editor.text(in: $0) }, selected)
        XCTAssertEqual(session.source(atRow: session.layout.headerRows[1] + 1)?.line, 10)
        editor.undoOverride?.undo()
        XCTAssertEqual(source.text, original)
        XCTAssertTrue(editor.text.contains("moving.txt:9\n"))
        editor.undoOverride?.redo()
        XCTAssertEqual(source.text, expected)
        XCTAssertTrue(editor.text.contains("moving.txt:10\n"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
        let outcome = await workspace.saveMultiBuffer(try XCTUnwrap(pane.selectedDocument), reason: .explicit)
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), expected)
    }

    func testLiveMultiBufferMirrorsUndoAndSavesOnlyOnRequest() async throws {
        let file = try write("mirror.txt", "before\ncontext\n")
        let workspace = makeWorkspace()
        let (document, source) = try await open(file, in: workspace)
        source.selectedRange = NSRange(location: 9, length: 0)
        _ = workspace.workbench.splitActivePane(edge: .trailing)
        workspace.multiBuffers.mirrorsVisibleSources = true
        let hit = IDEMultiBufferHit(url: file, startLine: 0, startColumn: 0, endLine: 0, endColumn: 6, kind: .match)
        workspace.openMultiBuffer(title: "Live", hits: [hit])
        let pane = workspace.workbench.activePane
        let tab = try XCTUnwrap(pane.selectedDocument)
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "before"), withText: "after 👋")
        viewer.commitPendingEdits()
        XCTAssertEqual(source.text, "after 👋\ncontext\n")
        XCTAssertEqual(source.selectedRange.location, 11)
        XCTAssertTrue(document.isDirty)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(workspace.recoveryCandidates().map { $0.manifest.documentID }, [document.id])
        viewer.textView.undoOverride?.undo()
        XCTAssertEqual(source.text, "before\ncontext\n")
        viewer.textView.undoOverride?.redo()
        XCTAssertEqual(source.text, "after 👋\ncontext\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\ncontext\n")
        let outcome = await workspace.saveMultiBuffer(tab, reason: .explicit)
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "after 👋\ncontext\n")
        XCTAssertTrue(session.linkedSources.isEmpty)
    }

    func testMultiBufferConflictReviewCancelThenKeepStagedAndSave() async throws {
        let file = try write("review.txt", "initial\n")
        let workspace = makeWorkspace()
        workspace.openProjectFolder(directory)
        let alerts = ScriptedAlertPresenter([.button(0), .button(1)])
        workspace.alertPresenter = alerts
        let hit = IDEMultiBufferHit(url: file, startLine: 0, startColumn: 0, endLine: 0, endColumn: 1, kind: .match)
        workspace.openMultiBuffer(title: "Review", hits: [hit])
        let pane = workspace.workbench.activePane
        let document = try XCTUnwrap(pane.selectedDocument)
        let viewer = try XCTUnwrap(workspace.host(for: pane.id).createdMultiBufferViewer)
        let session = try XCTUnwrap(viewer.session)
        viewer.textView.replace((viewer.textView.text as NSString).range(of: "initial"), withText: "draft 👋")
        viewer.commitPendingEdits()
        try "updated\n".write(to: file, atomically: true, encoding: .utf8)
        let first = await workspace.saveMultiBuffer(document, reason: .explicit)
        XCTAssertEqual(first, .conflict)
        XCTAssertTrue(alerts.asked.isEmpty)
        await workspace.reviewMultiBufferConflicts(session, document: document)
        XCTAssertEqual(session.saveConflicts.count, 1)
        XCTAssertEqual(session.excerpts[0].originalText, "initial\n")
        let accessory = try XCTUnwrap(alerts.asked.first?.accessory)
        let columns = accessory.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
        XCTAssertEqual(columns.map(\.string), ["updated\n", "draft 👋\n"])
        XCTAssertTrue(columns.allSatisfy { !$0.isEditable && $0.isSelectable })
        await workspace.reviewMultiBufferConflicts(session, document: document)
        XCTAssertTrue(session.saveConflicts.isEmpty)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "updated\n")
        let second = await workspace.saveMultiBuffer(document, reason: .explicit)
        XCTAssertEqual(second, .saved)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "draft 👋\n")
    }

    func testMultiBufferRecoversLatestDirtyExcerptWithoutWritingChangedSource() async throws {
        let file = try write("sample.txt", "before\n")
        let other = try write("clean.txt", "unchanged\n")
        let first = makeWorkspace()
        let hits = [file, other].map {
            IDEMultiBufferHit(url: $0, startLine: 0, startColumn: 0, endLine: 0, endColumn: 1, kind: .match)
        }
        first.openMultiBuffer(title: "Search", hits: hits)
        let buffer = try XCTUnwrap(first.multiBuffers.all.first?.session)
        for edit in ["draft", "latest 👋"] {
            XCTAssertTrue(buffer.takeEdits(from: buffer.layout.text.replacingOccurrences(of: "before", with: edit)))
            first.multiBufferDidChange(buffer)
            let flushed = await first.recoveryJournal.flush()
            XCTAssertTrue(flushed)
        }
        let session = try await crash(first)
        try "external".write(to: file, atomically: true, encoding: .utf8)
        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        let draft = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == buffer.id })
        XCTAssertNil(draft.url)
        XCTAssertTrue(draft.isDirty)
        let (text, _) = try await shownText(of: draft, in: second)
        XCTAssertTrue(text.contains("sample.txt:1"))
        XCTAssertTrue(text.contains("latest 👋"))
        XCTAssertFalse(text.contains("unchanged"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external")
    }

    func testDirtyFileBackedAndUntitledEditsComeBackWithTheirSelectionAndTheFileIsUntouched() async throws {
        let file = try write("sample.txt", "before\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        XCTAssertTrue(document.isFileBacked)
        XCTAssertEqual(textView.accessibilityEditorLabel, "sample.txt, editor", "VoiceOver names the editor by its file")
        edit(textView, NSRange(location: 0, length: 6), "edited ünï 👩🏽‍💻", document: document)
        textView.selectedRange = NSRange(location: 2, length: 3)
        // One pane, one editor: capture each buffer before the next tab takes the view.
        let editedText = textView.text
        XCTAssertEqual(editedText, "edited ünï 👩🏽‍💻\n")
        first.newFile()
        let untitled = try XCTUnwrap(first.workbench.activePane.selectedDocument)
        let untitledView = first.host(for: first.workbench.activePaneID).textView
        untitledView.insertText("scratch\r\nline")
        untitled.isDirty = true
        let untitledLive = untitledView.text
        XCTAssertTrue(untitledLive.hasPrefix("scratch"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\n", "nothing was saved")

        let session = try await crash(first)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\n")

        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        let report = try XCTUnwrap(second.lastRecoveryRestore)
        XCTAssertEqual(Set(report.restoredIntoTabs), [document.id, untitled.id])
        XCTAssertEqual(report.conflicts, [])
        let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        XCTAssertTrue(restored.isDirty)
        let (text, selection) = try await shownText(of: restored, in: second)
        XCTAssertEqual(text, editedText)
        XCTAssertEqual(selection, NSRange(location: 2, length: 3))
        let restoredUntitled = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == untitled.id })
        XCTAssertTrue(restoredUntitled.isDirty)
        let (untitledText, _) = try await shownText(of: restoredUntitled, in: second)
        XCTAssertEqual(untitledText, untitledLive)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\n", "restoring never writes the file")
    }

    func testANonUTF8FileKeepsItsEncodingThroughRecoveryAndSave() async throws {
        let file = try write("latin.txt", "caf\u{E9}\n", encoding: .isoLatin1)
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        let encoding = document.encoding
        XCTAssertNotEqual(encoding, .utf8)
        edit(textView, NSRange(location: 0, length: 0), "\u{E0} la ", document: document)
        let session = try await crash(first)

        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        XCTAssertEqual(restored.encoding, encoding)
        let (text, _) = try await shownText(of: restored, in: second)
        XCTAssertEqual(text, "\u{E0} la caf\u{E9}\n")
        let result = await second.saveDocument(restored, reason: .explicit)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(try Data(contentsOf: file), "\u{E0} la caf\u{E9}\n".data(using: .isoLatin1))
    }

    /// The file changed on disk after the edits were made: the buffer keeps the edits, the file keeps
    /// the other version, and the banner offers Reload, Keep Mine and Compare.
    func testAnExternalChangeSinceTheEditsKeepsBothVersionsAndRaisesTheBanner() async throws {
        let file = try write("conflict.txt", "base\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        edit(textView, NSRange(location: 0, length: 4), "mine", document: document)
        let session = try await crash(first)
        try "theirs\n".write(to: file, atomically: true, encoding: .utf8)

        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        XCTAssertEqual(second.lastRecoveryRestore?.conflicts, [file.standardizedFileURL.path])
        let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        let (text, _) = try await shownText(of: restored, in: second)
        XCTAssertEqual(text, "mine\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "theirs\n")
        await eventually("the conflict banner never showed") { second.externalChangeState(of: restored) == .changedOnDisk }

        // Keep Mine then save: the user's version wins only because they chose it.
        second.keepMineFromBanner(restored)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "theirs\n", "keeping the buffer does not write")
    }

    func testReloadFromTheBannerTakesTheDiskVersionAndDropsTheCopy() async throws {
        let file = try write("reload.txt", "base\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        edit(textView, NSRange(location: 0, length: 4), "mine", document: document)
        let session = try await crash(first)
        try "theirs\n".write(to: file, atomically: true, encoding: .utf8)

        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        _ = try await shownText(of: restored, in: second)
        try await second.reloadDocumentFromDisk(restored)
        XCTAssertFalse(restored.isDirty)
        await second.recoveryJournal.flush()
        XCTAssertEqual(second.recoveryStore?.documentIDs(), [])
    }

    func testADeletedFileComesBackAsItsEditsWithTheDeletedBanner() async throws {
        let file = try write("gone.txt", "base\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        edit(textView, NSRange(location: 4, length: 0), "+", document: document)
        let session = try await crash(first)
        try FileManager.default.removeItem(at: file)

        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        let (text, _) = try await shownText(of: restored, in: second)
        XCTAssertEqual(text, "base+\n")
        await eventually("the deleted banner never showed") { second.externalChangeState(of: restored) == .deletedOnDisk }
    }

    /// The session entry was never written (it failed, or the window never saved one): the copy
    /// still opens, in the first window of the next launch.
    func testACopyWithoutASessionOpensAsANewTab() async throws {
        let file = try write("orphan.txt", "base\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        edit(textView, NSRange(location: 0, length: 4), "kept", document: document)
        let flushed = await first.recoveryJournal.flush()
        XCTAssertTrue(flushed)
        first.recoveryJournal.stop()

        let second = makeWorkspace()
        second.adoptsOrphanedRecovery = []
        await second.persistence.restoreAndWait(IDEWindowSession(windowID: UUID()))
        XCTAssertEqual(second.lastRecoveryRestore?.reopened, [document.id])
        let reopened = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        XCTAssertTrue(reopened.isDirty)
        XCTAssertEqual(reopened.url?.standardizedFileURL, file.standardizedFileURL)
        let (text, _) = try await shownText(of: reopened, in: second)
        XCTAssertEqual(text, "kept\n")
        // Copied into the adopting window's folder, then the orphan folder went.
        XCTAssertEqual(second.recoveryStore?.documentIDs(), [document.id])
        XCTAssertEqual(IDERecoveryStore.orphanedStores(in: sessionFiles, knownWindowIDs: [second.windowID]).count, 0)
    }

    func testSavingRemovesTheCopyAndUnsavedOnlyBuffersAreKept() async throws {
        let a = try write("a.txt", "a\n")
        let b = try write("b.txt", "b\n")
        let workspace = makeWorkspace()
        let (documentA, viewA) = try await open(a, in: workspace)
        edit(viewA, NSRange(location: 0, length: 1), "A", document: documentA)
        let (documentB, viewB) = try await open(b, in: workspace)
        edit(viewB, NSRange(location: 0, length: 1), "B", document: documentB)
        await workspace.recoveryJournal.flush()
        XCTAssertEqual(workspace.recoveryStore?.documentIDs(), [documentA.id, documentB.id])

        _ = await workspace.saveDocument(documentB, reason: .explicit)
        await workspace.recoveryJournal.flush()
        XCTAssertEqual(workspace.recoveryStore?.documentIDs(), [documentA.id])
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "a\n")
    }

    /// The recovery folder cannot be written: the user is told once, the last good copy is kept, and
    /// writing again later says so.
    func testAFailedRecoveryWriteIsReportedAndThePreviousCopySurvives() async throws {
        let file = try write("fail.txt", "base\n")
        let workspace = makeWorkspace()
        var posts: [(String, IDENotificationSeverity)] = []
        workspace.recoveryJournal.post = { title, _, severity in posts.append((title, severity)) }
        let (document, textView) = try await open(file, in: workspace)
        edit(textView, NSRange(location: 0, length: 4), "good", document: document)
        await workspace.recoveryJournal.flush()
        let store = try XCTUnwrap(workspace.recoveryStore)
        XCTAssertEqual(store.load().documents.map(\.text), ["good\n"])

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path) }
        textView.replace(NSRange(location: 0, length: 4), withText: "newer")
        let failed = await workspace.recoveryJournal.flush()
        XCTAssertFalse(failed)
        textView.replace(NSRange(location: 0, length: 5), withText: "newest")
        _ = await workspace.recoveryJournal.flush()
        XCTAssertEqual(posts.filter { $0.1 == .error }.count, 1, "one notification per run of failures")
        XCTAssertTrue(workspace.recoveryJournal.currentFailure?.isPermissionDenied == true)
        XCTAssertEqual(store.load().documents.map(\.text), ["good\n"], "the last valid copy survives")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path)
        let recovered = await workspace.recoveryJournal.flush()
        XCTAssertTrue(recovered)
        XCTAssertEqual(store.load().documents.map(\.text), ["newest\n"])
        XCTAssertEqual(posts.last?.1, .success)
    }

    // MARK: Audit CE-23 follow-up (docs/audit/core-editor/FULL_APP_RECOVERY_VERIFICATION.md)

    /// Several carets come back as several, for the shown tab and for one that was in the
    /// background when the copy was taken. Before, only the first range reached the editor.
    func testEveryCaretComesBackForTheShownAndABackgroundTab() async throws {
        let a = try write("carets-a.txt", "alpha\nbeta\ngamma\n")
        let b = try write("carets-b.txt", "one\ntwo\n")
        let first = makeWorkspace()
        let (documentA, viewA) = try await open(a, in: first)
        edit(viewA, NSRange(location: 0, length: 0), "// ", document: documentA)
        let caretsA = [NSRange(location: 3, length: 0), NSRange(location: 9, length: 4), NSRange(location: 14, length: 0)]
        viewA.selectedRanges = caretsA
        XCTAssertEqual(viewA.selectedRanges, caretsA)

        // B takes the view; A is now a background tab and keeps its carets in the document.
        let (documentB, viewB) = try await open(b, in: first)
        XCTAssertEqual(documentA.selectedRanges, caretsA, "switching away dropped the extra carets")
        edit(viewB, NSRange(location: 0, length: 0), "+", document: documentB)
        let caretsB = [NSRange(location: 1, length: 0), NSRange(location: 5, length: 0)]
        viewB.selectedRanges = caretsB

        // Back to A in the same window: its carets come back.
        let (_, shownA) = try await shownText(of: documentA, in: first)
        XCTAssertEqual(shownA, caretsA[0])
        XCTAssertEqual(first.host(for: first.workbench.activePaneID).textView.selectedRanges, caretsA)
        let (_, _) = try await shownText(of: documentB, in: first)
        first.host(for: first.workbench.activePaneID).textView.selectedRanges = caretsB

        let session = try await crash(first)
        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        for (document, carets) in [(documentA, caretsA), (documentB, caretsB)] {
            let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
            XCTAssertEqual(restored.selectedRanges, carets)
            _ = try await shownText(of: restored, in: second)
            let pane = try XCTUnwrap(second.workbench.panes.first { $0.documents.contains { $0 === restored } })
            XCTAssertEqual(second.host(for: pane.id).textView.selectedRanges, carets, "\(document.displayName)")
        }
    }

    /// Moving one caret of a background tab (go to line, a jump) drops the old extra carets.
    func testSettingOnlyTheSelectionDropsSavedCarets() {
        let document = WorkbenchDocument(text: "abcdef")
        document.setSelectedRanges([NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)],
                                   primary: NSRange(location: 1, length: 0))
        XCTAssertEqual(document.selectedRanges.count, 2)
        document.selectedRange = NSRange(location: 5, length: 0)
        XCTAssertEqual(document.selectedRanges, [NSRange(location: 5, length: 0)])
        XCTAssertEqual(document.multipleSelectedRanges, [])
    }

    /// Writes an orphan window folder (a window whose session entry was never stored).
    private func orphanStore() -> IDERecoveryStore {
        IDERecoveryStore.forWindow(UUID(), in: sessionFiles)
    }

    private func orphanManifest(_ id: UUID, name: String) -> IDERecoveryManifest {
        IDERecoveryManifest(
            documentID: id, url: nil, displayName: name, encodingID: "utf8", languageIdentifier: nil,
            selectedRanges: [IDERecoveryRange(NSRange(location: 0, length: 0))], diskBaseline: nil,
            hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: ""
        )
    }

    /// An orphan folder with one readable and one damaged entry: the readable one opens and moves
    /// into this window, the damaged one is kept (moved to Unreadable) with its body intact.
    /// Before, adopting the readable one removed the whole orphan folder.
    func testAdoptingAMixedOrphanFolderKeepsTheDamagedEntry() async throws {
        let orphan = orphanStore()
        let good = UUID(), damaged = UUID()
        try orphan.write(orphanManifest(good, name: "Good"), text: "readable")
        let damagedEntry = try orphan.write(orphanManifest(damaged, name: "Damaged"), text: "original")
        try Data("corrupted but maybe salvageable".utf8).write(to: orphan.directory.appendingPathComponent(damagedEntry.bodyFile))

        let second = makeWorkspace()
        second.adoptsOrphanedRecovery = []
        await second.persistence.restoreAndWait(IDEWindowSession(windowID: UUID()))
        let report = try XCTUnwrap(second.lastRecoveryRestore)
        XCTAssertEqual(report.reopened, [good])
        XCTAssertEqual(report.invalid, ["\(orphan.directory.lastPathComponent)/\(damaged.uuidString).json"])
        XCTAssertEqual(report.movedIntoWindow, [good])
        let quarantine = URL(fileURLWithPath: try XCTUnwrap(report.quarantined.first))
        XCTAssertEqual(try String(contentsOf: quarantine.appendingPathComponent(damagedEntry.bodyFile), encoding: .utf8),
                       "corrupted but maybe salvageable")
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent("\(damaged.uuidString).json").path))
        XCTAssertEqual(second.recoveryStore?.load().documents.map(\.text), ["readable"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.directory.path), "nothing else was left in the orphan folder")
        XCTAssertTrue(second.notifications.items.contains { $0.title == "Some recovery data could not be read" })
    }

    /// An adopted copy this window could not write (too large to copy here) stays in its orphan
    /// folder; the one it wrote leaves it. Before, the whole orphan folder was removed after a pass
    /// that reported success.
    func testAnAdoptedCopyThatWasNotWrittenHereStaysInItsOrphanFolder() async throws {
        let orphan = orphanStore()
        let small = UUID(), large = UUID()
        try orphan.write(orphanManifest(small, name: "Small"), text: "short")
        let largeText = String(repeating: "x", count: 500)
        try orphan.write(orphanManifest(large, name: "Large"), text: largeText)

        let second = makeWorkspace()
        second.recoveryJournal.maximumUTF16Length = 100
        second.adoptsOrphanedRecovery = []
        await second.persistence.restoreAndWait(IDEWindowSession(windowID: UUID()))
        let report = try XCTUnwrap(second.lastRecoveryRestore)
        XCTAssertEqual(Set(report.reopened), [small, large])
        XCTAssertEqual(report.movedIntoWindow, [small])
        XCTAssertEqual(orphan.documentIDs(), [large])
        XCTAssertEqual(orphan.load().documents.map(\.text), [largeText], "the only copy of the large buffer was kept")
        XCTAssertEqual(second.recoveryStore?.documentIDs(), [small])
    }

    /// A damaged copy in the window's own folder is reported, kept (moved aside) and not deleted by
    /// the journal; the tab's next copy does not replace it. Before, the first pass with no buffer
    /// for it removed the manifest and the body.
    func testADamagedCopyInTheWindowsOwnFolderSurvivesTheJournal() async throws {
        let file = try write("damaged.txt", "base\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        edit(textView, NSRange(location: 0, length: 4), "mine", document: document)
        let session = try await crash(first)
        let ownStore = try XCTUnwrap(first.recoveryStore)
        let entry = try XCTUnwrap(ownStore.load().documents.first?.manifest)
        try Data("damaged".utf8).write(to: ownStore.directory.appendingPathComponent(entry.bodyFile))

        let second = makeWorkspace()
        await second.persistence.restoreAndWait(session)
        let report = try XCTUnwrap(second.lastRecoveryRestore)
        XCTAssertEqual(report.invalid.count, 1)
        let quarantine = URL(fileURLWithPath: try XCTUnwrap(report.quarantined.first))
        let restored = try XCTUnwrap(second.workbench.allDocuments().first { $0.id == document.id })
        // The tab is edited again and journaled under the same document id.
        let (_, _) = try await shownText(of: restored, in: second)
        let view = second.host(for: second.workbench.activePaneID).textView
        edit(view, NSRange(location: 0, length: 0), "new ", document: restored)
        let flushed = await second.recoveryJournal.flush()
        XCTAssertTrue(flushed)
        XCTAssertEqual(try String(contentsOf: quarantine.appendingPathComponent(entry.bodyFile), encoding: .utf8), "damaged")
        XCTAssertEqual(second.recoveryStore?.load().documents.map(\.text), ["new base\n"])
    }

    /// A confirmed close or quit discards the window's copies, including one a pass was writing
    /// at that moment, so the next launch does not offer the discarded text as an orphan.
    func testDiscardingAWindowThenRelaunchingBringsNothingBack() async throws {
        let file = try write("closed.txt", "base\n")
        let first = makeWorkspace()
        let (document, textView) = try await open(file, in: first)
        edit(textView, NSRange(location: 0, length: 4), "dropped", document: document)
        await first.recoveryJournal.flush()
        textView.replace(NSRange(location: 0, length: 7), withText: "dropped again")
        // The window close / quit was confirmed while a pass may be running.
        let pass = Task { await first.recoveryJournal.flush() }
        first.recoveryJournal.discardAllNow()
        _ = await pass.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.recoveryStore!.directory.path))

        let second = makeWorkspace()
        second.adoptsOrphanedRecovery = []
        await second.persistence.restoreAndWait(IDEWindowSession(windowID: UUID()))
        XCTAssertEqual(second.lastRecoveryRestore?.reopened, [])
        XCTAssertFalse(second.workbench.allDocuments().contains { $0.id == document.id })
    }

    func testDiscardingDropsTheFolder() async throws {
        let file = try write("discard.txt", "base\n")
        let workspace = makeWorkspace()
        let (document, textView) = try await open(file, in: workspace)
        edit(textView, NSRange(location: 0, length: 1), "B", document: document)
        await workspace.recoveryJournal.flush()
        let store = try XCTUnwrap(workspace.recoveryStore)
        XCTAssertFalse(store.documentIDs().isEmpty)
        workspace.recoveryJournal.discardAllNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))
    }
}
