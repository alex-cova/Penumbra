import Foundation
@testable import Penumbra
import XCTest

/// Saves and session restores that meet something else touching the same file: another program,
/// a rename, a second save. None of them may lose text or put the wrong text on disk.
@MainActor
final class SaveReliabilityTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: The writer

    func testMappingForTheBufferIsWhatWasWrittenNotWhatTheFileBecame() throws {
        let url = directory.appendingPathComponent("a.txt")
        let footer = try DocumentWriter.write(.contiguous("written by the editor\n"), to: url, mapsResult: true)
        // Another program rewrites the file, shorter and in place, right after the save lands.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("x".utf8))
        try handle.close()

        let mapping = try XCTUnwrap(footer.mapping)
        XCTAssertEqual(mapping.size, footer.utf8Length)
        XCTAssertEqual(Data(mapping.bytes()), Data("written by the editor\n".utf8))
        XCTAssertNil(try DocumentWriter.write(.contiguous("y"), to: url).mapping, "only on request")
    }

    func testBeforeCommitSeesTheStagedBytesAndCanStopTheSave() throws {
        struct Stop: Error {}
        let url = try write("old\n", named: "a.txt")
        let seen = Box<(staged: String, destination: String)?>(nil)
        // The label tells `beforeCommit` from `progress`, which is a closure too.
        // swiftlint:disable:next trailing_closure
        XCTAssertThrowsError(try DocumentWriter.write(.contiguous("new\n"), to: url, beforeCommit: { staged, destination in
            seen.value = (
                try String(contentsOf: staged, encoding: .utf8), try String(contentsOf: destination, encoding: .utf8)
            )
            throw Stop()
        })) { XCTAssertTrue($0 is Stop) }
        XCTAssertEqual(seen.value?.staged, "new\n")
        XCTAssertEqual(seen.value?.destination, "old\n")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["a.txt"], "no temp left")
    }

    func testFileWithTheLongestAllowedNameCanBeSaved() throws {
        // 255 bytes, the most a file name may have; the second one ends in multi-byte characters.
        for name in [String(repeating: "n", count: 251) + ".txt", "a" + String(repeating: "é", count: 127)] {
            XCTAssertEqual(name.utf8.count, 255)
            let url = try write("old\n", named: name)
            _ = try DocumentWriter.write(.contiguous("new\n"), to: url)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new\n")
            XCTAssertLessThanOrEqual(DocumentWriter.stagedName(for: name).utf8.count, 255)
        }
        XCTAssertTrue(DocumentWriter.stagedName(for: "a.txt").hasPrefix(".a.txt.penumbra-"))
    }

    // MARK: Saving a document

    func testRenameDuringTheWriteKeepsTheNewFileAndLeavesTheDocumentModified() async throws {
        let old = try write("old\n", named: "old.txt")
        let renamed = directory.appendingPathComponent("new.txt")
        let document = WorkbenchDocument(url: old, displayName: "old.txt", text: "edited\n", isDirty: true)
        for destination in [nil, old] {
            document.url = old
            document.isDirty = true
            // The label tells `beforeCommit` from `progress`, which is a closure too.
            // swiftlint:disable:next trailing_closure
            _ = try await document.save(to: destination, beforeCommit: { _, _ in
                DispatchQueue.main.sync { MainActor.assumeIsolated { document.url = renamed } }
            })
            XCTAssertEqual(document.url, renamed, "the save must not undo the rename")
            XCTAssertTrue(document.isDirty, "new.txt does not hold the text yet")
        }
        _ = try await document.save()
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "edited\n")
        XCTAssertFalse(document.isDirty)
    }

    func testTwoSavesOfOneDocumentLandInOrder() async throws {
        let url = try write("0\n", named: "a.txt")
        let document = WorkbenchDocument(url: url, displayName: "a.txt", text: "first\n", isDirty: true)
        let entered = expectation(description: "the first save is about to land")
        let release = DispatchSemaphore(value: 0)
        let first = Task { @MainActor in
            // The label tells `beforeCommit` from `progress`, which is a closure too.
            // swiftlint:disable:next trailing_closure
            try await document.save(beforeCommit: { _, _ in
                entered.fulfill()
                release.wait()
            })
        }
        await fulfillment(of: [entered], timeout: 10)
        document.text = "second\n"
        document.contentGeneration &+= 1
        let second = Task { @MainActor in try await document.save() }
        // Time for the second save to overtake the first, if it could.
        try await Task.sleep(for: .milliseconds(100))
        release.signal()
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "second\n")
        XCTAssertFalse(document.isDirty)
    }

    // MARK: Session restore

    func testRestoredTabKeepsTheFilesEncoding() async throws {
        let url = directory.appendingPathComponent("utf16.txt")
        let bytes = Data([0xFF, 0xFE]) + "héllo\n".data(using: .utf16LittleEndian)!
        try bytes.write(to: url)
        let bench = EditorWorkbench()
        bench.openDocument(WorkbenchDocument(url: url, displayName: "utf16.txt"))
        try await bench.reloadFileBackedDocuments()

        let document = try XCTUnwrap(bench.activePane.documents.first)
        XCTAssertEqual(document.encoding, .utf16LE)
        _ = try await document.save()
        XCTAssertEqual(try Data(contentsOf: url), bytes, "a save after a relaunch must not convert the file")
    }

    func testRestoredTabWhoseFileCannotBeReadCannotOverwriteIt() async throws {
        // Not text in any encoding, so the load fails while the file is there.
        let bytes = Data([0x80, 0x00, 0x00, 0x81, 0x00, 0x00, 0xC0])
        let url = directory.appendingPathComponent("a.txt")
        try bytes.write(to: url)
        let document = WorkbenchDocument(url: url, displayName: "a.txt")
        document.isFileBacked = true
        document.pendingState = TextViewState(text: "")
        let bench = EditorWorkbench()
        bench.openDocument(document)
        try await bench.reloadFileBackedDocuments()

        XCTAssertTrue(document.isContentUnavailable)
        do {
            _ = try await document.save()
            XCTFail("the save must be refused")
        } catch DocumentWriteError.contentNotLoaded {}
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        // Under another name nothing is lost, and the tab is an ordinary one afterwards.
        let copy = directory.appendingPathComponent("copy.txt")
        _ = try await document.save(to: copy)
        XCTAssertFalse(document.isContentUnavailable)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testRestoredTabWhoseFileIsGoneCanStillBeSaved() async throws {
        let url = directory.appendingPathComponent("gone.txt")
        let bench = EditorWorkbench()
        bench.openDocument(WorkbenchDocument(url: url, displayName: "gone.txt", text: "kept\n"))
        try await bench.reloadFileBackedDocuments()
        let document = try XCTUnwrap(bench.activePane.documents.first)
        XCTAssertFalse(document.isContentUnavailable)
        _ = try await document.save()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "kept\n")
    }

    func testEditMadeWhileTheSessionLoadsIsKept() async throws {
        let first = try write("first on disk\n", named: "1.txt")
        let second = try write("second on disk\n", named: "2.txt")
        let edited = WorkbenchDocument(url: first, displayName: "1.txt", text: "first on disk\n")
        let bench = EditorWorkbench()
        bench.openDocument(edited)
        bench.openDocument(WorkbenchDocument(url: second, displayName: "2.txt", text: "stale"))
        // The resolver runs before each load, so the edit lands after the first file was read.
        let resolver: @Sendable (WorkbenchDocument) -> TreeSitterLanguage? = { document in
            if document.url == second {
                edited.text = "typed\n"
                edited.isDirty = true
                edited.contentGeneration &+= 1
            }
            return nil
        }
        try await bench.reloadFileBackedDocuments(languageResolver: resolver)
        XCTAssertEqual(bench.activePane.documents[0].text, "typed\n")
        XCTAssertTrue(bench.activePane.documents[0].isDirty)
        XCTAssertNotNil(bench.activePane.documents[1].pendingState)
    }

    func testReusedTemporaryTabTakesTheNewFilesEncoding() {
        let bench = EditorWorkbench()
        let first = WorkbenchDocument(url: directory.appendingPathComponent("a.txt"), text: "a")
        first.encoding = .utf16LE
        let slot = bench.activePane.openDocument(first, asTemporary: true)
        let second = WorkbenchDocument(url: directory.appendingPathComponent("b.txt"), text: "b")
        XCTAssertTrue(bench.activePane.openDocument(second, asTemporary: true) === slot)
        XCTAssertEqual(slot.encoding, .utf8)
    }

    // MARK: Helpers

    private func write(_ text: String, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: false, encoding: .utf8)
        return url
    }

    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }
}
