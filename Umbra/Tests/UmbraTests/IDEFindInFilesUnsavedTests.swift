import AppKit
import EditorIntelligence
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// Find and Replace in Files see unsaved edits through the window's real search path (audit:
/// `docs/audit/core-editor/evidence/unsaved-project-search-fixture.swift`). Autosave is off so the
/// buffer stays unsaved for the whole test.
@MainActor
final class IDEFindInFilesUnsavedTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace!
    private var savedAutosave = true

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            savedAutosave = IDEPreferences.shared.saveWhenIdle
            IDEPreferences.shared.saveWhenIdle = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("find-unsaved-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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

    private func eventually(_ message: String, seconds: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), message)
    }

    private func openAndEdit(_ name: String, disk: String, buffer: String) async throws -> (URL, WorkbenchDocument) {
        let url = directory.appendingPathComponent(name)
        try disk.write(to: url, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: url)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        await eventually("never loaded") { host.textView.text == disk }
        host.textView.replace(NSRange(location: 0, length: (disk as NSString).length), withText: buffer)
        document.isDirty = true
        return (url, document)
    }

    private func search(_ query: String) async -> [ProjectSearchResult] {
        workspace.findInFiles.query = query
        let before = workspace.findInFiles.resultsVersion
        workspace.runFindInFiles()
        await eventually("search never finished") { workspace.findInFiles.resultsVersion != before }
        return workspace.findInFiles.hits
    }

    func testFindInFilesListsAMatchOnlyInTheUnsavedBufferAndDropsOneRemovedFromIt() async throws {
        let (url, _) = try await openAndEdit("added.txt", disk: "baseline\n", buffer: "unsavedneedle\n")
        let added = await search("unsavedneedle")
        XCTAssertEqual(added.map(\.url.standardizedFileURL), [url.standardizedFileURL])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "baseline\n", "searching never saves")

        let (removedURL, _) = try await openAndEdit("removed.txt", disk: "oldneedle\n", buffer: "gone\n")
        let removed = await search("oldneedle")
        XCTAssertFalse(removed.contains { $0.url.standardizedFileURL == removedURL.standardizedFileURL })
    }

    func testReplaceInFilesChangesTheUnsavedOnlyMatchInItsEditorAndLeavesTheDiskAlone() async throws {
        let (url, document) = try await openAndEdit("replace.txt", disk: "baseline\n", buffer: "unsavedneedle here\n")
        // Typing groups into one undo step for a second (`TimedUndoManager`); let the setup edit close
        // its group so the undo below is the replacement's alone.
        try await Task.sleep(for: .milliseconds(1_200))
        workspace.findInFiles.query = "unsavedneedle"
        workspace.findInFiles.replacement = "done"
        workspace.replaceInFiles()
        await eventually("no preview") { workspace.workspaceEditPreview != nil }
        let preview = try XCTUnwrap(workspace.workspaceEditPreview)
        XCTAssertEqual(preview.plan.entries.count, 1)
        XCTAssertEqual(preview.plan.entries.first?.url.standardizedFileURL, url.standardizedFileURL)
        let applied = await preview.apply()
        XCTAssertTrue(applied)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        XCTAssertEqual(host.textView.text, "done here\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "baseline\n")
        // One undo step restores the buffer.
        host.textView.undoManager?.undo()
        XCTAssertEqual(host.textView.text, "unsavedneedle here\n")
    }

    func testReopeningProjectClearsSearchHitsAndInvalidatesAnExistingPreview() async throws {
        let file = directory.appendingPathComponent("replace.txt")
        try "original needle\n".write(to: file, atomically: true, encoding: .utf8)
        let hits = await search("needle")
        XCTAssertEqual(hits.count, 1)
        workspace.findInFiles.replacement = "replacement"
        workspace.replaceInFiles()
        await eventually("no replacement preview") { workspace.workspaceEditPreview != nil }
        let preview = try XCTUnwrap(workspace.workspaceEditPreview)

        workspace.openProjectFolder(directory)
        XCTAssertTrue(workspace.findInFiles.hits.isEmpty)
        let applied = await preview.apply()
        XCTAssertFalse(applied)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original needle\n")
    }
}
