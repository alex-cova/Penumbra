import AppKit
import EditorIntelligence
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// A multibuffer tab comes back after a relaunch: the recipe it is stored as, and the trip
/// through a window session.
@MainActor
final class IDEMultiBufferRecipeTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/project")
    private let fileA = URL(fileURLWithPath: "/project/src/A.swift")
    private let outside = URL(fileURLWithPath: "/elsewhere/B.swift")

    private func numbered(_ count: Int, name: String = "line") -> String {
        (1...count).map { "\(name) \($0)\n" }.joined()
    }

    private func hit(_ url: URL, line: Int, column: Int = 0, length: Int = 4) -> IDEMultiBufferHit {
        IDEMultiBufferHit(url: url, startLine: line, startColumn: column, endLine: line, endColumn: column + length, kind: .match)
    }

    private func excerpts(_ source: String) -> [IDEMultiBufferExcerpt] {
        IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 20), hit(outside, line: 2)], context: 1) { _ in source }
    }

    func testARecipeSurvivesJSONAndRebuildsTheExcerpts() throws {
        let source = numbered(30)
        let original = excerpts(source)
        let recipe = IDEMultiBufferRecipe.make(title: "Search: line", excerpts: original, collapsed: [original[1].id], root: root)
        XCTAssertEqual(recipe.excerpts.map(\.path), ["src/A.swift", "src/A.swift", "/elsewhere/B.swift"])
        XCTAssertEqual(recipe.excerpts.map(\.isRelative), [true, true, false])

        let decoded = try XCTUnwrap(IDEMultiBufferRecipe.decode(try XCTUnwrap(recipe.encoded())))
        XCTAssertEqual(decoded, recipe)
        let restored = decoded.excerpts(root: root) { _ in source }
        XCTAssertEqual(restored.excerpts.map(\.startLine), original.map(\.startLine))
        XCTAssertEqual(restored.excerpts.map(\.originalText), original.map(\.originalText))
        XCTAssertEqual(restored.excerpts.map(\.url), original.map { $0.url.standardizedFileURL })
        XCTAssertEqual(restored.excerpts.map(\.marks), original.map(\.marks))
        XCTAssertEqual(restored.collapsed, [1])
        XCTAssertTrue(restored.excerpts.allSatisfy { !$0.isDirty })
    }

    func testTheLinesAreReadAgainAndMarksOnlyComeBackOnTheSameLines() throws {
        let source = numbered(30)
        let recipe = IDEMultiBufferRecipe.make(title: "S", excerpts: excerpts(source), collapsed: [], root: root)
        let changed = source.replacingOccurrences(of: "line 6\n", with: "LINE SIX\n")
        let restored = recipe.excerpts(root: root) { _ in changed }
        XCTAssertTrue(restored.excerpts[0].originalText.contains("LINE SIX"), "the file as it is now")
        XCTAssertTrue(restored.excerpts[0].marks.isEmpty, "the lines changed, the marks no longer fit")
        XCTAssertFalse(restored.excerpts[1].marks.isEmpty)
    }

    func testAnEditedExcerptStoresNoMarksAndItsOriginalLines() {
        let source = numbered(30)
        var edited = excerpts(source)
        edited[0].text = edited[0].text.replacingOccurrences(of: "line 6", with: "typed")
        let recipe = IDEMultiBufferRecipe.make(title: "S", excerpts: edited, collapsed: [], root: root)
        XCTAssertTrue(recipe.excerpts[0].marks.isEmpty)
        let restored = recipe.excerpts(root: root) { _ in source }
        XCTAssertEqual(restored.excerpts[0].originalText, edited[0].originalText)
        XCTAssertFalse(restored.excerpts[0].isDirty)
    }

    func testExcerptsThatCannotBeReadAreLeftOut() {
        let source = numbered(30)
        let recipe = IDEMultiBufferRecipe.make(title: "S", excerpts: excerpts(source), collapsed: [0, 2], root: root)
        let restored = recipe.excerpts(root: root) { $0.lastPathComponent == "A.swift" ? "only\n" : nil }
        // The first excerpt's lines are past the file's end now, the second's too, the third's file is gone.
        XCTAssertTrue(restored.excerpts.isEmpty)
        XCTAssertTrue(restored.collapsed.isEmpty)

        let partial = recipe.excerpts(root: root) { $0.lastPathComponent == "A.swift" ? source : nil }
        XCTAssertEqual(partial.excerpts.count, 2)
        XCTAssertEqual(partial.excerpts.map(\.id), [0, 1])
        XCTAssertEqual(partial.collapsed, [0])
    }

    func testARecipeFromANewerBuildIsRefused() throws {
        var recipe = IDEMultiBufferRecipe.make(title: "S", excerpts: excerpts(numbered(30)), collapsed: [], root: root)
        recipe.version = IDEMultiBufferRecipe.currentVersion + 1
        XCTAssertNil(IDEMultiBufferRecipe.decode(try XCTUnwrap(recipe.encoded())))
        XCTAssertNil(IDEMultiBufferRecipe.decode(Data("nonsense".utf8)))
    }

    func testTheFingerprintIsStable() {
        XCTAssertEqual(IDEMultiBufferRecipe.fingerprint(of: ""), 14695981039346656037)
        XCTAssertEqual(IDEMultiBufferRecipe.fingerprint(of: "a"), 12638187200555641996)
        XCTAssertNotEqual(IDEMultiBufferRecipe.fingerprint(of: "ab"), IDEMultiBufferRecipe.fingerprint(of: "ba"))
    }

    // MARK: - Through a window

    func testATabIsStoredWithTheWindowSessionAndRebuiltInAnotherWindow() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("multibuffer-restore-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Sample.swift")
        try numbered(30).write(to: file, atomically: true, encoding: .utf8)

        let first = IDEWorkspace()
        first.bootstrap()
        first.openProjectFolder(directory)
        defer { first.teardown() }
        first.openMultiBuffer(title: "Usages (2)", hits: [hit(file, line: 5), hit(file, line: 20)])
        let tab = try XCTUnwrap(first.workbench.allDocuments().first { $0.contentKind == .multiBuffer })
        let session = try XCTUnwrap(first.multiBuffers.session(for: tab.id))
        session.setCollapsed([nil, true])

        let stored = first.makeSession()
        let state = try XCTUnwrap(stored.restoration)
        let decoded = try JSONDecoder().decode(EditorRestorationState.self, from: JSONEncoder().encode(state))

        let second = IDEWorkspace()
        second.bootstrap()
        second.openProjectFolder(directory)
        defer { second.teardown() }
        second.workbench.restore(from: decoded)
        second.markRestoredMultiBuffersClean()
        let back = try XCTUnwrap(second.workbench.allDocuments().first { $0.contentKind == .multiBuffer })
        XCTAssertEqual(back.id, tab.id)
        XCTAssertFalse(back.isDirty)
        XCTAssertNil(second.multiBuffers.session(for: back.id), "built when first shown")

        second.restoreMultiBufferSession(for: back)
        let rebuilt = try XCTUnwrap(second.multiBuffers.session(for: back.id))
        XCTAssertEqual(rebuilt.title, "Usages (2)")
        XCTAssertEqual(rebuilt.excerpts.map(\.originalText), session.excerpts.map(\.originalText))
        XCTAssertEqual(rebuilt.layout.marks, session.layout.marks)
        XCTAssertEqual(rebuilt.collapsedFlags, [false, true])
    }
}
