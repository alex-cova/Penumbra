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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(IDEWindowSession(windowID: UUID()))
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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(IDEWindowSession(windowID: UUID()))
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
        await second.restoreStoredSessionAndWait(IDEWindowSession(windowID: UUID()))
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
        await second.restoreStoredSessionAndWait(session)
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
        await second.restoreStoredSessionAndWait(IDEWindowSession(windowID: UUID()))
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
