import XCTest
import EditorIntelligence
@testable import JavaIntelligence

/// Umbra's bridge hands every file-backed buffer to the workspace with an elided snapshot (no
/// `text`, a range reader). The overlay must index those, opened and edited, or an unsaved
/// declaration in a tab never reaches the other open files.
final class JavaOverlayElidedTests: XCTestCase {
    private func elided(_ text: String, id: DocumentID, version: Int, url: URL) -> Document {
        let length = (text as NSString).length
        let reader = TextRangeReader(utf16Length: length) { offset, count in
            (text as NSString).substring(with: NSRange(location: offset, length: count))
        }
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            id: id, url: url, displayName: url.lastPathComponent,
            contentSnapshot: TextSnapshot(version: version, utf16Length: length, text: nil, rangeReader: reader),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100), languageIdentifier: "java"
        )
    }

    /// Polls for a condition the overlay must reach, bounded; not a timing assumption.
    private func until(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }

    func testElidedBuffersReachTheOverlayWhenOpenedAndEdited() async throws {
        let index = JavaIndex()
        let service = JavaOverlayService(index: index, debounceMilliseconds: 10)
        let workspace = Workspace()
        let task = await service.connect(to: workspace)
        defer { task.cancel() }
        let url = URL(fileURLWithPath: "/tmp/app/Widget-\(UUID().uuidString).java")
        let id = DocumentID()

        await workspace.openDocument(elided("package app;\nclass Widget { }", id: id, version: 1, url: url))
        let opened = await until { await index.classStub(qualifiedName: "app.Widget") != nil }
        XCTAssertTrue(opened, "an opened file-backed buffer is indexed")

        await workspace.updateDocument(elided("package app;\nclass Widget { }\nclass Gadget { }", id: id, version: 2, url: url))
        let edited = await until { await index.classStub(qualifiedName: "app.Gadget") != nil }
        XCTAssertTrue(edited, "an unsaved declaration typed into it is indexed")
        let version = await index.overlayDeclarationsVersion
        XCTAssertGreaterThanOrEqual(version, 2)
    }

    /// The close waits for the parse cache, and so for the parse, before it removes what the file declared.
    func testAFileClosedWhileItIsParsedLeavesNothingBehind() async throws {
        let index = JavaIndex()
        let service = JavaOverlayService(index: index, parseCache: JavaDocumentParseCache(), debounceMilliseconds: 10)
        let workspace = Workspace()
        let task = await service.connect(to: workspace)
        defer { task.cancel() }

        let methods = (0 ..< 4_000).map { "    int value\($0)() { return \($0); }" }.joined(separator: "\n")
        let text = "package app;\nclass Closing {\n\(methods)\n}"
        let id = DocumentID()
        let started = expectation(description: "the file is being read")
        started.assertForOverFulfill = false
        let closed = DispatchSemaphore(value: 0)
        let reader = TextRangeReader(utf16Length: (text as NSString).length) { offset, count in
            started.fulfill()
            // Held until the close is on its way; the service cannot take it before the parse is awaited.
            _ = closed.wait(timeout: .now() + 5)
            closed.signal()
            return (text as NSString).substring(with: NSRange(location: offset, length: count))
        }
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        await workspace.openDocument(Document(
            id: id, url: URL(fileURLWithPath: "/tmp/app/Closing.java"), displayName: "Closing.java",
            contentSnapshot: TextSnapshot(version: 1, utf16Length: (text as NSString).length, text: nil, rangeReader: reader),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100), languageIdentifier: "java"
        ))
        await fulfillment(of: [started], timeout: 5)
        await workspace.closeDocument(id)
        closed.signal()

        // Parses run one at a time, so once this later file is indexed the closed one has been dealt with.
        await workspace.openDocument(elided(
            "package app;\nclass Later { }", id: DocumentID(), version: 1, url: URL(fileURLWithPath: "/tmp/app/Later.java")))
        let later = await until { await index.classStub(qualifiedName: "app.Later") != nil }
        XCTAssertTrue(later)
        let left = await index.classStub(qualifiedName: "app.Closing")
        XCTAssertNil(left, "a closed file must not go on declaring classes")
    }

    /// Only the classes that changed are read again, so what the others promise has to be kept.
    func testClosingOneFileKeepsWhatTheOthersDeclare() async throws {
        let index = JavaIndex()
        func stubs(_ name: String) -> [JavaClassStub] {
            JavaSourceStubBuilder.build(
                source: "package lib;\npublic class \(name) {\n    @Nullable public String find\(name)() { return null; }\n}",
                url: URL(fileURLWithPath: "/lib/\(name).java"), inferringReturns: true).classes
        }
        await index.replaceOverlay(removing: [], adding: stubs("First"))
        await index.replaceOverlay(removing: [], adding: stubs("Second"))
        let both = await index.nullnessNames().buffers.nullableMethods
        XCTAssertEqual(both, ["findFirst", "findSecond"])
        let before = await index.overlayDeclarationsVersion

        await index.replaceOverlay(removing: ["lib.First"], adding: [])
        let one = await index.nullnessNames().buffers.nullableMethods
        XCTAssertEqual(one, ["findSecond"])
        let removed = await index.overlayDeclarationsVersion
        XCTAssertGreaterThan(removed, before)
        await index.replaceOverlay(removing: [], adding: stubs("Second"))
        let unchanged = await index.overlayDeclarationsVersion
        XCTAssertEqual(unchanged, removed, "the same declarations again")
        await index.setOverlay([:])
        let none = await index.nullnessNames().buffers.nullableMethods
        XCTAssertEqual(none, [])
    }
}
