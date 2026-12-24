import AppKit
import Foundation
import Penumbra
@testable import Umbra
import XCTest

/// The file changes while Umbra is in the middle of something: between the conflict check and the
/// write, while a reload reads, right after a save or a load. Each used to lose one side's text
/// without a word. The write's progress callback runs before the file is replaced, which makes the
/// moment repeatable.
@MainActor
final class SaveRaceTests: XCTestCase, @unchecked Sendable {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var directory: URL!
    private var workspace: IDEWorkspace!
    // swiftlint:enable implicitly_unwrapped_optional
    private var savedPolicy: IDEExternalChangePolicy = .always

    override func setUp() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        savedPolicy = IDEPreferences.shared.externalChangePolicy
        IDEPreferences.shared.externalChangePolicy = .always
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        workspace = IDEWorkspace()
        workspace.bootstrap()
    }

    override func tearDown() async throws {
        workspace?.teardown()
        IDEPreferences.shared.externalChangePolicy = savedPolicy
        IDEWorkspace.isSessionPersistenceEnabled = true
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Between the check and the write

    func testAChangeDuringAnUnattendedSaveIsNotOverwritten() async throws {
        let (document, _, url) = try await open("a.txt", "base\n", editedTo: "mine\n")
        let outcome = await workspace.saveDocument(document, reason: .autosaveIdle, progress: once {
            try? "theirs\n".write(to: url, atomically: true, encoding: .utf8)
        })
        XCTAssertEqual(outcome, .conflict)
        XCTAssertEqual(try text(of: url), "theirs\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(workspace.externalChangeState(of: document), .changedOnDisk)
    }

    func testAChangeDuringTheUsersSaveAsksBeforeOverwriting() async throws {
        let (document, _, url) = try await open("b.txt", "base\n", editedTo: "mine\n")
        var asked = 0
        workspace.saveConflictResolver = { _ in asked += 1; return .overwrite }
        let outcome = await workspace.saveDocument(document, reason: .explicit, progress: once {
            try? "theirs\n".write(to: url, atomically: true, encoding: .utf8)
        })
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(try text(of: url), "mine\n")
        XCTAssertFalse(document.isDirty)
    }

    func testARenameDuringTheSaveIsFollowed() async throws {
        let (document, _, url) = try await open("old.txt", "base\n", editedTo: "mine\n")
        let renamed = directory.appendingPathComponent("new.txt")
        let outcome = await workspace.saveDocument(document, reason: .autosaveIdle, progress: once {
            try? FileManager.default.moveItem(at: url, to: renamed)
            DispatchQueue.main.sync { MainActor.assumeIsolated { document.url = renamed } }
        })
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(document.url, renamed)
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(try text(of: renamed), "mine\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the save brought the old name back")
    }

    func testAFileReachedThroughALinkIsCheckedToo() async throws {
        let target = try write("target.txt", "base\n")
        let link = directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let (document, _) = try await show(link, editedTo: "mine\n")
        try "theirs\n".write(to: target, atomically: true, encoding: .utf8)
        let outcome = await workspace.saveDocument(document, reason: .autosaveIdle)
        XCTAssertEqual(outcome, .conflict)
        XCTAssertEqual(try text(of: target), "theirs\n")
    }

    func testANewFilesNameTakenMeanwhileIsNotOverwritten() async throws {
        let proposed = directory.appendingPathComponent("new.txt")
        let document = WorkbenchDocument(displayName: "new.txt", text: "mine\n", isDirty: true)
        document.proposedURL = proposed
        workspace.workbench.openDocument(document)
        try "theirs\n".write(to: proposed, atomically: true, encoding: .utf8)
        let taken = await workspace.saveDocument(document, reason: .autosaveIdle)
        XCTAssertEqual(taken, .skippedUntitled)

        try FileManager.default.removeItem(at: proposed)
        let during = await workspace.saveDocument(document, reason: .autosaveIdle, progress: once {
            try? "theirs\n".write(to: proposed, atomically: true, encoding: .utf8)
        })
        XCTAssertEqual(during, .skippedUntitled)
        XCTAssertEqual(try text(of: proposed), "theirs\n")
        XCTAssertTrue(document.isDirty)

        // The save panel offers that same name and asks before replacing it: then it is replaced.
        let confirmed = await workspace.write(document, to: proposed, reason: .explicit)
        XCTAssertEqual(confirmed, .saved)
        XCTAssertEqual(try text(of: proposed), "mine\n")
    }

    // MARK: What the buffer is compared with

    func testAChangeRightAfterASaveIsNotTakenForOurs() async throws {
        let url = try write("c.txt", "ours\n")
        let wrote = try XCTUnwrap(DiskSnapshot.captureNow(url: url))
        let sync = IDEOpenDocumentDiskSync()
        sync.isDirty = { _ in true }
        sync.setOpenFiles([url.path])
        try "theirs\n".write(to: url, atomically: true, encoding: .utf8)
        sync.noteSaved(path: url.path, wrote: wrote)
        let changed = await sync.diskChangedSinceLoad(path: url.path)
        XCTAssertTrue(changed)
        await eventually { sync.state(for: url.path) == .changedOnDisk }
    }

    func testAChangeBetweenLoadingAndRegisteringIsSeen() async throws {
        let url = try write("d.txt", "loaded\n")
        let sync = IDEOpenDocumentDiskSync()
        var reloads = 0
        sync.isDirty = { _ in false }
        sync.reload = { path in
            reloads += 1
            sync.noteLoading(path: path)
            sync.noteReloaded(path: path)
        }
        sync.noteLoading(path: url.path)
        try "changed since\n".write(to: url, atomically: true, encoding: .utf8)
        sync.setOpenFiles([url.path])
        await eventually { reloads == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reloads, 1)
        let changed = await sync.diskChangedSinceLoad(path: url.path)
        XCTAssertFalse(changed)
    }

    // MARK: Reloads

    func testAReloadNobodyAskedForKeepsWhatWasTypedMeanwhile() async throws {
        let (document, host, url) = try await open("e.txt", "base\n", editedTo: nil)
        try "theirs\n".write(to: url, atomically: true, encoding: .utf8)
        // Typed after the reload was decided, before its file was read.
        host.textView.text = "typed\n"
        document.isDirty = true
        let replaced = try await workspace.reloadDocumentFromDisk(document, discardingEdits: false)
        XCTAssertFalse(replaced)
        XCTAssertEqual(host.textView.text, "typed\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(workspace.externalChangeState(of: document), .changedOnDisk)

        try await workspace.reloadDocumentFromDisk(document)
        XCTAssertEqual(host.textView.text, "theirs\n", "a reload the user chose discards")
    }

    func testAFileThatIsNoLongerTextDoesNotEmptyItsTab() async throws {
        let (document, host, url) = try await open("f.txt", "text\n", editedTo: nil)
        try Data([0x80, 0x00, 0x00, 0x81, 0x00, 0x00, 0xC0]).write(to: url, options: .atomic)
        do {
            try await workspace.reloadDocumentFromDisk(document)
            XCTFail("a binary file is not text to reload")
        } catch {}
        XCTAssertEqual(host.textView.text, "text\n")
    }

    // MARK: Saving everything

    func testTypingDuringASaveIsNotAFailedSave() async throws {
        let (document, host, url) = try await open("g.txt", "base\n", editedTo: "first\n")
        let done = Flag()
        let typeMore: @MainActor @Sendable () -> Void = { host.textView.text = "second\n" }
        let outcome = await workspace.saveDocument(document, reason: .autosaveIdle) { _, _ in
            guard done.setIfUnset() else {
                return
            }
            DispatchQueue.main.sync { MainActor.assumeIsolated { typeMore() } }
        }
        XCTAssertEqual(outcome, .saved)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(try text(of: url), "first\n")

        var report = IDESaveAllReport()
        report.changedDuringSave = ["g.txt"]
        XCTAssertFalse(report.isComplete)
        XCTAssertTrue(report.failures.isEmpty, "autosave reports failures; this is not one")
    }

    func testAFileEditedWhileAnotherIsAskedAboutIsSavedBeforeClosing() async throws {
        let (first, host, url) = try await open("h.txt", "base\n", editedTo: "first edit\n")
        let untitled = WorkbenchDocument(displayName: "Untitled", text: "scratch", isDirty: true)
        workspace.workbench.activePane.documents.append(untitled)
        workspace.closePromptResolver = { document, _ in
            XCTAssertTrue(document === untitled)
            host.textView.text = "second edit\n"
            first.isDirty = true
            return .discard
        }
        let mayClose = await workspace.saveForClosing([first, untitled])
        XCTAssertTrue(mayClose)
        XCTAssertFalse(first.isDirty)
        XCTAssertEqual(try text(of: url), "second edit\n")
    }

    // MARK: One buffer per file

    func testOpeningAnOpenFileInASplitShowsTheSameBuffer() async throws {
        let (document, _, url) = try await open("i.txt", "base\n", editedTo: "unsaved\n")
        await workspace.openDocument(from: url, inRightSplit: true)
        XCTAssertEqual(workspace.workbench.panes.count, 2)
        XCTAssertTrue(workspace.workbench.activePane.selectedDocument === document)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually { host.textView.text == "unsaved\n" }
        XCTAssertTrue(document.isDirty)
    }

    func testOpeningAFileSavedFromAnUntitledTabFindsItsTab() async throws {
        let url = directory.appendingPathComponent("j.txt").standardizedFileURL
        workspace.openUntitled(displayName: "j.txt", text: "typed\n", inNewSplit: nil)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let outcome = await workspace.write(document, to: url, reason: .explicit)
        XCTAssertEqual(outcome, .saved)
        workspace.newFile()
        await workspace.openDocument(from: url)
        XCTAssertTrue(workspace.workbench.activePane.selectedDocument === document)
        XCTAssertEqual(workspace.workbench.allDocuments().filter { $0.url == url }.count, 1)
    }

    // MARK: Helpers

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(name).standardizedFileURL
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func text(of url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func open(
        _ name: String, _ text: String, editedTo edited: String?
    // swiftlint:disable:next large_tuple
    ) async throws -> (WorkbenchDocument, IDEEditorPaneHost, URL) {
        let url = try write(name, text)
        let (document, host) = try await show(url, editedTo: edited)
        return (document, host, url)
    }

    private func show(_ url: URL, editedTo edited: String?) async throws -> (WorkbenchDocument, IDEEditorPaneHost) {
        let text = try text(of: url)
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually { host.textView.text == text }
        if let edited {
            host.textView.text = edited
            document.isDirty = true
        }
        return (document, host)
    }

    private func eventually(seconds: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }

    /// A progress callback that runs `body` once, before the file is replaced.
    private func once(_ body: @escaping @Sendable () -> Void) -> @Sendable (Int64, Int64) -> Void {
        let done = Flag()
        return { _, _ in if done.setIfUnset() { body() } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        func setIfUnset() -> Bool {
            lock.withLock {
                defer { isSet = true }
                return !isSet
            }
        }
    }
}
