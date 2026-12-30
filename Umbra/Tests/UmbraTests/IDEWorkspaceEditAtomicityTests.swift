import AppKit
import EditorIntelligence
import Foundation
@testable import Penumbra
@testable import Umbra
import XCTest

/// A workspace edit applies whole or not at all: it is checked against the text it was planned from, and a
/// failure part way through puts back what was already changed.
@MainActor
final class IDEWorkspaceEditAtomicityTests: XCTestCase, @unchecked Sendable {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("atomic-\(UUID().uuidString)", isDirectory: true)
    private lazy var host = Host(root: root)

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appendingPathComponent(name).path)
        }
        try FileManager.default.removeItem(at: root)
    }

    func testAPlanThatStillMatchesApplies() async throws {
        let a = try write("A.java", "int id;\n")

        let result = await apply(plan([a]).workspaceEdit())

        XCTAssertTrue(result.isSuccess, "\(result.failures)")
        XCTAssertEqual(try read(a), "int identifier;\n")
    }

    func testAFileChangedSinceThePlanRefusesTheWholeEdit() async throws {
        let a = try write("A.java", "int id;\n")
        let b = try write("B.java", "int id;\n")
        let edit = plan([a, b]).workspaceEdit()
        _ = try write("B.java", "// moved\nint id;\n")

        let result = await apply(edit)

        XCTAssertEqual(Array(result.failures.keys), [b])
        XCTAssertTrue(result.appliedFiles.isEmpty)
        XCTAssertEqual(try read(a), "int id;\n")
        XCTAssertEqual(try read(b), "// moved\nint id;\n")
    }

    func testApplyingTheSameEditTwiceRefusesTheSecondTime() async throws {
        let a = try write("A.java", "int id;\n")
        let edit = plan([a]).workspaceEdit()

        let first = await apply(edit)
        let second = await apply(edit)

        XCTAssertTrue(first.isSuccess)
        XCTAssertFalse(second.isSuccess)
        XCTAssertEqual(try read(a), "int identifier;\n")
    }

    func testAReadOnlyFileLeavesTheOthersAlone() async throws {
        let a = try write("A.java", "int id;\n")
        let b = try write("B.java", "int id;\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: b.path)

        let result = await apply(plan([a, b]).workspaceEdit())

        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(try read(a), "int id;\n")
        XCTAssertEqual(try read(b), "int id;\n")
    }

    func testAMissingFileToDeleteRefusesTheWholeEdit() async throws {
        let a = try write("A.java", "int id;\n")
        var edit = plan([a]).workspaceEdit()
        edit.fileDeletions = [root.appendingPathComponent("Gone.java")]

        let result = await apply(edit)

        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(try read(a), "int id;\n")
    }

    func testAFailureWhileRenamingPutsBackTheEditedFiles() async throws {
        let a = try write("A.java", "int id;\n")
        let b = try write("B.java", "int id;\n")
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        textView.text = "int id;\n"
        host.live[b] = textView
        host.renameError = CocoaError(.fileWriteNoPermission)
        var edit = plan([a, b]).workspaceEdit()
        edit.fileRenames = [(from: a, to: root.appendingPathComponent("C.java"))]

        let result = await apply(edit)

        XCTAssertFalse(result.isSuccess)
        XCTAssertTrue(result.appliedFiles.isEmpty, "\(result.appliedFiles)")
        XCTAssertEqual(try read(a), "int id;\n")
        XCTAssertEqual(textView.text, "int id;\n")
    }

    func testAPreviewRefusesFilesThatChangedWhileItWasOpen() async throws {
        let a = try write("A.java", "int id;\n")
        var applied = false
        let model = IDEWorkspaceEditPreviewModel(plan: plan([a]), currentText: { try? String(contentsOf: $0, encoding: .utf8) }, apply: { _ in
            applied = true
            return WorkspaceEditApplyResult()
        })
        _ = try write("A.java", "int id; // edited\n")

        let done = await model.apply()

        XCTAssertFalse(done)
        XCTAssertFalse(applied)
        XCTAssertEqual(model.errorSummary?.contains("A.java"), true, model.errorSummary ?? "no error")
    }

    // MARK: - Helpers

    private final class Host: IDEWorkspaceEditHost {
        let editProjectRoot: URL?
        var live: [URL: TextView] = [:]
        var renameError: Error?

        init(root: URL) { editProjectRoot = root }

        func editTarget(for url: URL) async -> IDEWorkspaceEditTarget { live[url].map { .live($0) } ?? .closed }
        func renameFile(from: URL, to: URL) throws {
            if let renameError {
                throw renameError
            }
            try FileManager.default.moveItem(at: from, to: to)
        }
        func moveFile(from: URL, to: URL) throws { try renameFile(from: from, to: to) }
        func deleteFile(at url: URL) throws { try FileManager.default.removeItem(at: url) }
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    /// Renames `id` on the first line of each file, the way a plan built from that text would.
    private func plan(_ urls: [URL]) -> WorkspaceEditPlan {
        let start = TextPosition(line: 0, column: 4, utf16Offset: 4)
        let end = TextPosition(line: 0, column: 6, utf16Offset: 6)
        let entries = urls.map { url in
            WorkspaceEditPlanEntry(
                url: url, range: EditorIntelligence.TextRange(start: start, end: end), oldText: "id",
                newText: "identifier", lineText: "int id;"
            )
        }
        return WorkspaceEditPlan(entries: entries, title: "Rename")
    }

    private func apply(_ edit: WorkspaceEdit) async -> WorkspaceEditApplyResult {
        await IDEWorkspaceEditApplier(host: host).apply(edit)
    }
}
