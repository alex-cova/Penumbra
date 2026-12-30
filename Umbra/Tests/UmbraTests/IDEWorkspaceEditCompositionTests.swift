import AppKit
import EditorIntelligence
import Foundation
@testable import Penumbra
import XCTest
@testable import Umbra

/// An editor refuses edits while an input method composes in it. The applier says so and changes no other file.
@MainActor
final class IDEWorkspaceEditCompositionTests: XCTestCase {
    private final class Host: IDEWorkspaceEditHost {
        let editProjectRoot: URL?
        let textView: TextView
        let openURL: URL
        /// Off to stand for a composition that starts after the first check.
        var reportsComposition = true
        var renamed = false

        init(root: URL, openURL: URL, textView: TextView) {
            editProjectRoot = root
            self.openURL = openURL
            self.textView = textView
        }

        func isComposingText(in url: URL) -> Bool { reportsComposition && url == openURL && textView.isComposingText }
        func editTarget(for url: URL) async -> IDEWorkspaceEditTarget { url == openURL ? .live(textView) : .closed }
        func renameFile(from: URL, to: URL) throws { renamed = true }
        func moveFile(from: URL, to: URL) throws { renamed = true }
        func deleteFile(at: URL) throws {}
    }

    private var root: URL!
    private var open: URL!
    private var closed: URL!
    private var host: Host!
    private var client: NSTextInputClient!
    private let notFound = NSRange(location: NSNotFound, length: 0)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("compose-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        open = root.appendingPathComponent("Open.txt")
        closed = root.appendingPathComponent("Closed.txt")
        try "x\n".write(to: closed, atomically: true, encoding: .utf8)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        textView.text = "x\n"
        textView.selectedRange = NSRange(location: 1, length: 0)
        host = Host(root: root, openURL: open, textView: textView)
        client = try XCTUnwrap(textView.textInputViewForTesting as? NSTextInputClient)
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func rename() -> WorkspaceEdit {
        let start = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let end = TextPosition(line: 0, column: 1, utf16Offset: 1)
        let edit = EditorIntelligence.TextEdit(range: TextRange(start: start, end: end), replacement: "y")
        return WorkspaceEdit(changes: [open: [edit], closed: [edit]],
                             fileRenames: [(from: open, to: root.appendingPathComponent("New.txt"))])
    }

    func testNothingChangesWhileOneOfTheFilesIsComposing() async throws {
        let result = await IDEWorkspaceEditApplier(host: host).apply(rename())
        XCTAssertEqual(result.failures, [open: TextEditApplicator.composingMessage])
        XCTAssertTrue(result.appliedFiles.isEmpty)
        XCTAssertFalse(host.renamed)
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), "x\n")
    }

    /// The closed file is written first; the refusal in the editor puts it back.
    func testARefusedEditPutsBackTheFilesAlreadyChanged() async throws {
        host.reportsComposition = false
        let result = await IDEWorkspaceEditApplier(host: host).apply(rename())
        XCTAssertEqual(result.failures, [open: TextEditApplicator.composingMessage])
        XCTAssertTrue(result.appliedFiles.isEmpty, "\(result.appliedFiles)")
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), "x\n")
        XCTAssertFalse(host.renamed, "a file whose edits were refused is not renamed")
    }

    func testTheEditAppliesOnceTheCompositionEnds() async {
        client.insertText("か", replacementRange: notFound)
        let result = await IDEWorkspaceEditApplier(host: host).apply(rename())
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(host.textView.text, "yか\n")
        XCTAssertTrue(host.renamed)
    }
}
