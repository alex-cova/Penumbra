import AppKit
import XCTest
@testable import Penumbra

@MainActor
final class WorkbenchSaveTests: XCTestCase {
    func testSaveFromLoadedDocumentMatchesFileAndClearsDirty() async throws {
        let url = try writeTempFile("hello save\n")
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let prepared = try makePreparedView(from: document)
        document.isDirty = true
        let materializeBefore = prepared.stringView.materializeCount
        let result = try await document.save(from: prepared.textView)
        XCTAssertTrue(result.generationMatched)
        XCTAssertTrue(result.compacted)
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), Data("hello save\n".utf8))
        XCTAssertEqual(prepared.stringView.materializeCount, materializeBefore)
        XCTAssertEqual(prepared.stringView.pieceCount, 1)
        XCTAssertEqual(prepared.stringView.addBufferByteCount, 0)
        XCTAssertEqual(document.url, url)
    }

    func testProgressCallbackGenerationBumpLeavesDirty() async throws {
        let url = try writeTempFile(String(repeating: "generation-bump-\n", count: 8_000))
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let prepared = try makePreparedView(from: document)
        document.isDirty = false
        let stringViewBox = StringViewBox(prepared.stringView)
        let bumpBox = FlagBox()
        let result = try await document.save(from: prepared.textView, progress: { written, _ in
            guard written > 0 else { return }
            bumpBox.lock.lock()
            let shouldBump = !bumpBox.flag
            bumpBox.flag = true
            bumpBox.lock.unlock()
            guard shouldBump else { return }
            stringViewBox.stringView.replaceText(in: NSRange(location: 0, length: 0), with: "!")
        })
        XCTAssertFalse(result.generationMatched)
        XCTAssertFalse(result.compacted)
        XCTAssertTrue(document.isDirty)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix("generation-bump-"))
        XCTAssertGreaterThan(prepared.stringView.pieceCount, 1)
    }

    func testFileBackedSaveWithoutViewThrowsBufferUnavailable() async throws {
        let url = try writeTempFile("no view\n")
        let document = try await WorkbenchDocument.load(contentsOf: url)
        document.pendingState = nil
        do {
            _ = try await document.save()
            XCTFail("expected bufferUnavailable")
        } catch DocumentWriteError.bufferUnavailable {
            // expected
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "no view\n")
    }

    func testEditingBackgroundBufferDuringSaveLeavesNewEditUnsaved() async throws {
        let original = String(repeating: "background\n", count: 8_000)
        let url = try writeTempFile(original)
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let buffer = StringViewBox(try XCTUnwrap(document.pendingState).stringView)
        // Generations start at a per-document base, so "not edited yet" is the value before the save.
        let startGeneration = buffer.stringView.contentGenerationSnapshot
        let result = try await document.save(progress: { written, _ in
            if written > 0, buffer.stringView.contentGenerationSnapshot == startGeneration {
                buffer.stringView.replaceText(in: NSRange(location: 0, length: 0), with: "new ")
            }
        })

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
        XCTAssertFalse(result.generationMatched)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(document.rangeReader?.substring(utf16Offset: 0, length: 4), "new ")

        _ = try await document.save()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new " + original)
        XCTAssertFalse(document.isDirty)
    }

    func testEditingUntitledTextDuringSaveLeavesNewEditUnsaved() async throws {
        let original = String(repeating: "untitled\n", count: 8_000)
        let document = WorkbenchDocument(displayName: "Untitled", text: original)
        let dest = try uniqueDest(named: "untitled.txt")
        let result = try await document.save(to: dest, progress: { written, _ in
            guard written > 0 else { return }
            DispatchQueue.main.sync { document.text = "new " + original }
        })

        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), original)
        XCTAssertFalse(result.generationMatched)
        XCTAssertTrue(document.isDirty)

        _ = try await document.save()
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "new " + original)
        XCTAssertFalse(document.isDirty)
    }

    func testUntitledSaveWritesTextAndUpdatesURL() async throws {
        let document = WorkbenchDocument(displayName: "Untitled", text: "hello untitled")
        let dest = try uniqueDest(named: "untitled.txt")
        let result = try await document.save(to: dest)
        XCTAssertFalse(result.compacted)
        XCTAssertTrue(result.generationMatched)
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(document.url, dest)
        XCTAssertEqual(document.displayName, "untitled.txt")
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "hello untitled")
        XCTAssertFalse(document.isFileBacked)
    }

    func testSaveInfersLanguageIdentifierFromDestinationExtension() async throws {
        let document = WorkbenchDocument(displayName: "Untitled", text: "# Title")
        let dest = try uniqueDest(named: "notes.md")
        _ = try await document.save(to: dest)
        XCTAssertEqual(document.languageIdentifier, "markdown")
    }

    func testSaveAsUpdatesURL() async throws {
        let source = try writeTempFile("original body\n")
        let document = try await WorkbenchDocument.load(contentsOf: source)
        let prepared = try makePreparedView(from: document)
        let dest = try uniqueDest(named: "renamed.txt")
        let result = try await document.save(from: prepared.textView, to: dest)
        XCTAssertTrue(result.generationMatched)
        XCTAssertEqual(document.url, dest)
        XCTAssertEqual(document.displayName, "renamed.txt")
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "original body\n")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original body\n")
        XCTAssertTrue(document.isFileBacked)
    }

    func testFailedSaveAsKeepsOriginalFileAndDirtyBufferForRetry() async throws {
        let source = try writeTempFile("original\n")
        let document = try await WorkbenchDocument.load(contentsOf: source)
        let buffer = try XCTUnwrap(document.pendingState).stringView
        buffer.replaceText(in: NSRange(location: 0, length: 0), with: "edited ")
        document.isDirty = true
        let destination = try uniqueDest(named: "occupied.txt")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let sentinel = destination.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        do {
            _ = try await document.save(to: destination)
            XCTFail("Expected saving over a nonempty directory to fail")
        } catch DocumentWriteError.ioFailure {
            // The original path and the edited buffer must remain available for retry.
        }
        XCTAssertEqual(document.url, source)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original\n")
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep")
        assertNoWriterTemps(in: destination.deletingLastPathComponent())

        let retry = destination.deletingLastPathComponent().appendingPathComponent("retry.txt")
        _ = try await document.save(to: retry)
        XCTAssertEqual(try String(contentsOf: retry, encoding: .utf8), "edited original\n")
        XCTAssertFalse(document.isDirty)
    }

    func testCancelPublicTextViewWriteLeavesDestUnchanged() async throws {
        let dest = try uniqueDest(named: "cancel.txt")
        let original = "do-not-replace-me"
        try original.write(to: dest, atomically: true, encoding: .utf8)
        let source = try writeTempFile(String(repeating: "cancel-me-\n", count: 20_000))
        let state = try await TextViewState.load(contentsOf: source)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(state)
        let viewBox = TextViewBox(textView)
        let destBox = URLBox(dest)
        let box = TaskBox()
        let task = Task {
            try await viewBox.textView.write(to: destBox.url, progress: { written, _ in
                if written > 0 {
                    box.task?.cancel()
                }
            })
        }
        box.task = task
        do {
            _ = try await task.value
            XCTFail("expected cancelled")
        } catch DocumentWriteError.cancelled {
            // expected
        }
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), original)
        assertNoWriterTemps(in: dest.deletingLastPathComponent())
    }

    func testSetStateDuringWriteDoesNotCompactTheNewBuffer() async throws {
        let urlA = try writeTempFile(String(repeating: "file-a-\n", count: 8_000))
        let urlB = try writeTempFile("file B different\n")
        let stateA = try await TextViewState.load(contentsOf: urlA)
        let stateB = try await TextViewState.load(contentsOf: urlB)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(stateA)
        let viewBox = TextViewBox(textView)
        let stateBox = TextViewStateBox(stateB)
        let bumpBox = FlagBox()
        let dest = try uniqueDest(named: "a.txt")
        let result = try await textView.write(to: dest, progress: { written, _ in
            guard written > 0 else { return }
            bumpBox.lock.lock()
            let shouldSwap = !bumpBox.flag
            bumpBox.flag = true
            bumpBox.lock.unlock()
            guard shouldSwap else { return }
            DispatchQueue.main.sync {
                viewBox.textView.setState(stateBox.state)
            }
        })
        XCTAssertFalse(result.generationMatched)
        XCTAssertFalse(result.compacted)
        XCTAssertEqual(stateB.stringView.substring(in: NSRange(location: 0, length: 17)), "file B different\n")
        XCTAssertEqual(stateB.stringView.addBufferByteCount, 0)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8).hasPrefix("file-a-"), true)
    }

    func testSaveDoesNotRebindRangeReaderAfterSetState() async throws {
        let urlA = try writeTempFile(String(repeating: "alpha-\n", count: 8_000))
        let urlB = try writeTempFile("beta document\n")
        let documentA = try await WorkbenchDocument.load(contentsOf: urlA)
        let documentB = try await WorkbenchDocument.load(contentsOf: urlB)
        let preparedA = try makePreparedView(from: documentA)
        let originalSlice = documentA.rangeReader?.substring(utf16Offset: 0, length: 7)
        XCTAssertEqual(originalSlice, "alpha-\n")
        let viewBox = TextViewBox(preparedA.textView)
        let stateBox = TextViewStateBox(documentB.pendingState!)
        let bumpBox = FlagBox()
        documentA.isDirty = false
        let result = try await documentA.save(from: preparedA.textView, progress: { written, _ in
            guard written > 0 else { return }
            bumpBox.lock.lock()
            let shouldSwap = !bumpBox.flag
            bumpBox.flag = true
            bumpBox.lock.unlock()
            guard shouldSwap else { return }
            DispatchQueue.main.sync {
                viewBox.textView.setState(stateBox.state)
            }
        })
        XCTAssertFalse(result.generationMatched)
        XCTAssertFalse(result.compacted)
        XCTAssertTrue(documentA.isDirty)
        XCTAssertEqual(documentA.rangeReader?.substring(utf16Offset: 0, length: 7), originalSlice)
        XCTAssertEqual(documentB.pendingState?.stringView.substring(in: NSRange(location: 0, length: 14)), "beta document\n")
    }

    func testCancelledQueuedWriteDoesNotAcquireLock() async throws {
        let source = try writeTempFile(String(repeating: "first-write-\n", count: 20_000))
        let state = try await TextViewState.load(contentsOf: source)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.setState(state)
        let viewBox = TextViewBox(textView)
        let dest1 = try uniqueDest(named: "first.txt")
        let dest2 = try uniqueDest(named: "second.txt")
        try "keep-second".write(to: dest2, atomically: true, encoding: .utf8)
        let started = FlagBox()
        let first = Task {
            try await viewBox.textView.write(to: dest1, progress: { written, _ in
                if written > 0 {
                    started.lock.lock()
                    started.flag = true
                    started.lock.unlock()
                }
            })
        }
        while !started.flag {
            await Task.yield()
        }
        let second = Task {
            try await viewBox.textView.write(to: dest2)
        }
        second.cancel()
        do {
            _ = try await second.value
            XCTFail("expected cancelled")
        } catch DocumentWriteError.cancelled {
            // expected
        }
        let firstResult = try await first.value
        XCTAssertTrue(firstResult.generationMatched)
        XCTAssertEqual(try String(contentsOf: dest2, encoding: .utf8), "keep-second")
        assertNoWriterTemps(in: dest2.deletingLastPathComponent())
    }

    private func writeEditorConfig(_ body: String, beside file: URL) throws {
        try ("root = true\n[*]\n" + body).write(
            to: file.deletingLastPathComponent().appendingPathComponent(".editorconfig"),
            atomically: true,
            encoding: .utf8
        )
    }

    func testOnSaveRulesEditTheBufferSoItMatchesTheFile() async throws {
        let url = try uniqueDest(named: "notes.txt")
        try "keep\r\nnext".write(to: url, atomically: true, encoding: .utf8)
        try writeEditorConfig(
            "trim_trailing_whitespace = true\ninsert_final_newline = true\nend_of_line = lf\n",
            beside: url
        )
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let prepared = try makePreparedView(from: document)
        prepared.textView.replace(NSRange(location: 4, length: 0), withText: "   ")
        document.isDirty = true

        let result = try await document.save(from: prepared.textView)

        let expected = "keep\nnext\n"
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), expected)
        XCTAssertEqual(prepared.textView.text, expected, "the buffer is the file's text")
        XCTAssertFalse(result.savedTextDiffersFromBuffer)
        XCTAssertTrue(result.generationMatched)
        XCTAssertFalse(document.isDirty)
        // Typing after the save edits the text the line index describes.
        prepared.textView.replace(NSRange(location: (expected as NSString).length, length: 0), withText: "end")
        XCTAssertEqual(prepared.textView.text, expected + "end")
        XCTAssertEqual(prepared.textView.lineCount, 3)

        let undoManager = try XCTUnwrap(prepared.textView.undoManager)
        undoManager.undo()
        undoManager.undo()
        XCTAssertEqual(prepared.textView.text, "keep   \r\nnext", "the on-save rules are one undo step of their own")
    }

    func testOnSaveRulesRewriteAContiguousDocumentsText() async throws {
        let url = try uniqueDest(named: "draft.txt")
        try writeEditorConfig("trim_trailing_whitespace = true\n", beside: url)
        let document = WorkbenchDocument(text: "a  \nb\t")
        document.isDirty = true
        _ = try await document.save(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "a\nb")
        XCTAssertEqual(document.text, "a\nb")
        XCTAssertFalse(document.isDirty)
    }

    func testEditorConfigCharsetDoesNotConvertAFileWithAByteOrderMark() async throws {
        let url = try uniqueDest(named: "utf16.txt")
        var bytes = Data([0xFF, 0xFE])
        bytes.append("hi\n".data(using: .utf16LittleEndian)!)
        try bytes.write(to: url)
        try writeEditorConfig("charset = utf-8\n", beside: url)
        let document = try await WorkbenchDocument.load(contentsOf: url)
        XCTAssertEqual(document.encoding, .utf16LE)
        let prepared = try makePreparedView(from: document)
        prepared.textView.replace(NSRange(location: 0, length: 0), withText: "o")
        _ = try await document.save(from: prepared.textView)
        var expected = Data([0xFF, 0xFE])
        expected.append("ohi\n".data(using: .utf16LittleEndian)!)
        XCTAssertEqual(try Data(contentsOf: url), expected)
        XCTAssertEqual(document.encoding, .utf16LE)
    }

    func testANewFileTakesTheEditorConfigCharsetAndRecordsIt() async throws {
        let url = try uniqueDest(named: "new.txt")
        try writeEditorConfig("charset = utf-8-bom\n", beside: url)
        let document = WorkbenchDocument(text: "hi")
        _ = try await document.save(to: url)
        XCTAssertEqual(try Data(contentsOf: url), Data([0xEF, 0xBB, 0xBF]) + Data("hi".utf8))
        XCTAssertEqual(document.encoding, .utf8WithBOM)
    }

    private func makePreparedView(from document: WorkbenchDocument) throws -> (textView: TextView, stringView: StringView) {
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        if let state = document.pendingState {
            textView.setState(state)
            document.pendingState = nil
            return (textView, state.stringView)
        }
        textView.text = document.text
        return (textView, StringView(string: document.text))
    }

    func testOverwriteOptionKeepsTheEncodingTheFileWasOpenedIn() async throws {
        let url = try uniqueDest(named: "utf16.txt")
        var bytes = Data([0xFF, 0xFE])
        bytes.append("hi\n".data(using: .utf16LittleEndian)!)
        try bytes.write(to: url)
        XCTAssertEqual(chmod(url.path, 0o444), 0)
        let document = try await WorkbenchDocument.load(contentsOf: url)
        XCTAssertEqual(document.encoding.id, "utf16le")
        _ = try await document.save(options: DocumentWriteOptions(overwritesReadOnlyFile: true))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    private func writeTempFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try text.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func uniqueDest(named name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent(name)
    }

    private func assertNoWriterTemps(in directory: URL, file: StaticString = #filePath, line: UInt = #line) {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let leftovers = items.filter {
            $0.lastPathComponent.contains(".penumbra-") && $0.pathExtension == "tmp"
        }
        XCTAssertTrue(leftovers.isEmpty, "leftover temps: \(leftovers)", file: file, line: line)
    }
}

private final class TextViewBox: @unchecked Sendable {
    let textView: TextView
    init(_ textView: TextView) {
        self.textView = textView
    }
}

private final class StringViewBox: @unchecked Sendable {
    let stringView: StringView
    init(_ stringView: StringView) {
        self.stringView = stringView
    }
}

private final class FlagBox: @unchecked Sendable {
    let lock = NSLock()
    var flag = false
}

private final class TaskBox: @unchecked Sendable {
    var task: Task<DocumentWriteResult, Error>?
}

private final class URLBox: @unchecked Sendable {
    let url: URL
    init(_ url: URL) {
        self.url = url
    }
}

private final class TextViewStateBox: @unchecked Sendable {
    let state: TextViewState
    init(_ state: TextViewState) {
        self.state = state
    }
}
