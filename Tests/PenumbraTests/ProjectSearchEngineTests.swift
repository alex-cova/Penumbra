import Foundation
import XCTest
import EditorIntelligence

/// Disk-wide search: enumeration policy (ignored directories, skipped extensions, size cap,
/// binary/symlink skip) and per-file matching (case sensitivity, whole word, regex, hit cap).
final class ProjectSearchEngineTests: XCTestCase {
// swiftlint:disable:previous type_body_length
    private var root: URL!
    private let engine = ProjectSearchEngine()

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-search-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("src/nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "nothing to see here\n".write(
            to: root.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try "func greet() {\n    print(\"hello needle world\")\n}\n".write(
            to: nested.appendingPathComponent("greet.swift"),
            atomically: true,
            encoding: .utf8
        )
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testSearchFindsHitInNestedFile() async throws {
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        XCTAssertEqual(hits.count, 1, "expected one hit in the nested fixture")
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.url.lastPathComponent, "greet.swift")
        XCTAssertTrue(hit.url.path.contains("/src/nested/"), "hit must come from the nested file")
        XCTAssertEqual(hit.line, 1, "0-based, matching WorkspaceSearchResult.line")
        XCTAssertTrue(hit.preview.contains("hello needle world"))
    }

    func testMissQueryReturnsEmpty() async {
        let hits = await engine.search(WorkspaceSearchQuery(text: "this-token-is-not-in-the-tree"), in: root)
        XCTAssertTrue(hits.isEmpty)
    }

    func testEmptyQueryReturnsEmpty() async {
        let whitespaceOnly = await engine.search(WorkspaceSearchQuery(text: "   "), in: root)
        XCTAssertTrue(whitespaceOnly.isEmpty)
        let empty = await engine.search(WorkspaceSearchQuery(text: ""), in: root)
        XCTAssertTrue(empty.isEmpty)
    }

    func testHitRangeLiesOnTheMatchingLine() async throws {
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        let hit = try XCTUnwrap(hits.first)

        let text = try String(contentsOf: hit.url, encoding: .utf8)
        let nsText = text as NSString
        let range = NSRange(location: hit.range.start.utf16Offset, length: hit.range.end.utf16Offset - hit.range.start.utf16Offset)
        XCTAssertEqual(nsText.substring(with: range).lowercased(), "needle")

        let lineRange = nsText.lineRange(for: NSRange(location: range.location, length: 0))
        XCTAssertEqual(NSIntersectionRange(range, lineRange), range, "chosen range must lie on the matching line")
    }

    func testFilesUnderRootFindsNestedFileAndSearchAgreesWithSearchByFileList() async {
        let files = await engine.files(under: root)
        XCTAssertTrue(files.contains { $0.lastPathComponent == "greet.swift" })
        let byRoot = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        let byFiles = await engine.search(WorkspaceSearchQuery(text: "needle"), files: files)
        XCTAssertEqual(byRoot.map(\.url), byFiles.map(\.url))
    }

    func testVisiblePathsReplaceTheWalkAndKeepTheFixedIgnoreList() async throws {
        try "needle\n".write(to: root.appendingPathComponent("kept.txt"), atomically: true, encoding: .utf8)
        let vendor = root.appendingPathComponent("vendor", isDirectory: true)
        try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
        try "needle\n".write(to: vendor.appendingPathComponent("hidden.txt"), atomically: true, encoding: .utf8)
        let git = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "needle\n".write(to: git.appendingPathComponent("packed-refs"), atomically: true, encoding: .utf8)

        let visible: Set<String> = ["kept.txt", ".git/packed-refs"]
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root, visibleRelativePaths: visible)
        XCTAssertEqual(hits.map(\.url.lastPathComponent), ["kept.txt"])

        // An explicit file list (Open Files, Changed Files) is what the user named, so the
        // visible set does not remove it.
        let hidden = vendor.appendingPathComponent("hidden.txt")
        let scoped = await engine.search(
            WorkspaceSearchQuery(text: "needle"),
            in: root,
            filter: ProjectSearchFilter(onlyFiles: [hidden]),
            visibleRelativePaths: visible
        )
        XCTAssertEqual(scoped.map(\.url.lastPathComponent), ["hidden.txt"])
    }

    func testAnEmptyVisibleSetDoesNotFallBackToTheWalk() async throws {
        let hits = await engine.search(WorkspaceSearchQuery(text: "hello"), in: root, visibleRelativePaths: [])
        XCTAssertTrue(hits.isEmpty)
    }

    func testIgnoredDirectoryIsSkipped() async throws {
        let ignored = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: true)
        try "needle\n".write(to: ignored.appendingPathComponent("packed-refs"), atomically: true, encoding: .utf8)

        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        XCTAssertFalse(hits.contains { $0.url.path.contains("/.git/") })
    }

    func testSkippedExtensionIsNotOpened() async throws {
        // A "png" with text content would match if opened; the extension skip must prevent that.
        try "needle\n".write(to: root.appendingPathComponent("image.png"), atomically: true, encoding: .utf8)

        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        XCTAssertFalse(hits.contains { $0.url.lastPathComponent == "image.png" })
    }

    func testOversizedFileIsSkipped() async throws {
        let big = root.appendingPathComponent("big.txt")
        let oneMegabyte = String(repeating: "x", count: 1_000_000)
        try (oneMegabyte + "needle").write(to: big, atomically: true, encoding: .utf8)

        let policy = FileEnumerationPolicy(maxFileByteCount: 100)
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root, policy: policy)
        XCTAssertFalse(hits.contains { $0.url.lastPathComponent == "big.txt" })
    }

    func testBinaryFileIsSkipped() async throws {
        let binary = root.appendingPathComponent("data.bin")
        var bytes = Array("needle".utf8)
        bytes.append(0)
        try Data(bytes).write(to: binary)

        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        XCTAssertFalse(hits.contains { $0.url.lastPathComponent == "data.bin" })
    }

    func testSymbolicLinkIsNotFollowedByDefault() async throws {
        let target = root.appendingPathComponent("src/nested/greet.swift")
        let link = root.appendingPathComponent("greet-link.swift")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let files = await engine.files(under: root)
        XCTAssertFalse(files.contains { $0.lastPathComponent == "greet-link.swift" })
    }

    func testMultipleHitsInOneFileAreAllReturnedWithIncreasingLines() async throws {
        let multi = root.appendingPathComponent("multi.txt")
        try "needle one\nplain\nneedle two\nneedle three\n".write(to: multi, atomically: true, encoding: .utf8)

        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), files: [multi])
        XCTAssertEqual(hits.map(\.line), [0, 2, 3])
    }

    func testHitsOnOneLineReportThatLineWhateverItsEnding() async throws {
        let text = "x = needle needle\r\nnone\r\nneedle\nneedle needle"
        try text.write(to: root.appendingPathComponent("lines.txt"), atomically: true, encoding: .utf8)
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root).filter { $0.url.lastPathComponent == "lines.txt" }
        XCTAssertEqual(hits.map(\.line), [0, 0, 2, 3, 3])
        XCTAssertEqual(hits.map(\.column), [4, 11, 0, 0, 7])
        XCTAssertEqual(hits.map(\.preview), ["x = needle needle", "x = needle needle", "needle", "needle needle", "needle needle"])
    }

    func testOpenDocumentHitsCountLinesAcrossSplitLineEndings() async throws {
        let text = "needle a needle\r\n\r\nneedle\rneedle\u{2028}b needle\nneedle"
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let workspace = Workspace()
        await workspace.openDocument(Document(
            displayName: "a.txt", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 1, height: 1)
        ))
        // The `\n` alternative starts a match between the two halves of a line ending.
        let query = WorkspaceSearchQuery(text: "needle|\\n", useRegularExpression: true)
        let hits = await WorkspaceSearchEngine().search(query, in: workspace)
        let words = hits.filter { $0.range.end.utf16Offset - $0.range.start.utf16Offset == 6 }
            .sorted { $0.range.start.utf16Offset < $1.range.start.utf16Offset }
        XCTAssertEqual(words.map(\.line), [0, 0, 2, 3, 4, 5])
        XCTAssertEqual(words.map(\.column), [0, 9, 0, 0, 2, 0])
        XCTAssertEqual(words.map(\.preview), ["needle a needle", "needle a needle", "needle", "needle", "b needle", "needle"])
    }

    func testHitCountIsCappedAtMaxResults() async throws {
        let many = root.appendingPathComponent("many.txt")
        let content = (0..<10).map { "needle \($0)" }.joined(separator: "\n")
        try content.write(to: many, atomically: true, encoding: .utf8)

        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), files: [many], maxResults: 3)
        XCTAssertEqual(hits.count, 3)
    }

    func testCaseSensitiveFlagRestrictsMatches() async throws {
        let file = root.appendingPathComponent("case.txt")
        try "Needle\nneedle\n".write(to: file, atomically: true, encoding: .utf8)

        let insensitive = await engine.search(WorkspaceSearchQuery(text: "needle", isCaseSensitive: false), files: [file])
        XCTAssertEqual(insensitive.count, 2)

        let sensitive = await engine.search(WorkspaceSearchQuery(text: "needle", isCaseSensitive: true), files: [file])
        XCTAssertEqual(sensitive.count, 1)
        XCTAssertEqual(sensitive.first?.line, 1)
    }

    func testMatchWholeWordFlagExcludesSubstringMatches() async throws {
        let file = root.appendingPathComponent("word.txt")
        try "needles\nneedle\n".write(to: file, atomically: true, encoding: .utf8)

        let contains = await engine.search(WorkspaceSearchQuery(text: "needle"), files: [file])
        XCTAssertEqual(contains.count, 2)

        let wholeWord = await engine.search(WorkspaceSearchQuery(text: "needle", matchWholeWord: true), files: [file])
        XCTAssertEqual(wholeWord.count, 1)
        XCTAssertEqual(wholeWord.first?.line, 1)
    }

    func testRegularExpressionFlagTreatsQueryAsAPattern() async throws {
        let file = root.appendingPathComponent("regex.txt")
        try "foo123\nfoobar\n".write(to: file, atomically: true, encoding: .utf8)

        let hits = await engine.search(WorkspaceSearchQuery(text: "foo\\d+", useRegularExpression: true), files: [file])
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.line, 0)
    }

    // MARK: - Filter

    /// A tree with `needle` in every file, to see which files a filter lets through.
    private func makeFilterTree() throws {
        let files = [
            "Top.java", "Top.kt", "src/A.java", "src/ATest.java", "src/deep/B.java",
            "build/Gen.java", "src/build/C.java", "docs/notes.md"
        ]
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "needle in \(file)\n".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func found(_ filter: ProjectSearchFilter) async -> [String] {
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root, filter: filter)
        let rootPath = root.resolvingSymlinksInPath().path
        return hits.map { $0.url.resolvingSymlinksInPath().path.replacingOccurrences(of: rootPath + "/", with: "") }.sorted()
    }

    func testNoFilterChangesNothing() async throws {
        try makeFilterTree()
        let plain = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root)
        let filtered = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root, filter: .none)
        XCTAssertEqual(plain.map(\.id), filtered.map(\.id))
        XCTAssertTrue(ProjectSearchFilter.none.isUnrestricted)
    }

    func testAMaskNarrowsTheFiles() async throws {
        try makeFilterTree()
        let java = await found(ProjectSearchFilter(mask: FileMask("*.java, !*Test.java, !build/**")))
        XCTAssertEqual(java, ["Top.java", "src/A.java", "src/build/C.java", "src/deep/B.java"])
    }

    func testANegatedDirectoryIsPrunedFromTheWalk() async throws {
        try makeFilterTree()
        let files = await engine.files(under: root, filter: ProjectSearchFilter(mask: FileMask("!build/")))
        let names = files.map(\.lastPathComponent)
        XCTAssertFalse(names.contains("Gen.java"))
        XCTAssertFalse(names.contains("C.java"), "`build/` is a directory of that name at any depth")
        XCTAssertTrue(names.contains("A.java"))
    }

    func testADirectoryScopeSearchesOnlyThatFolder() async throws {
        try makeFilterTree()
        let scoped = await found(ProjectSearchFilter(directory: root.appendingPathComponent("src")))
        XCTAssertEqual(scoped, ["src/A.java", "src/ATest.java", "src/build/C.java", "src/deep/B.java", "src/nested/greet.swift"])
    }

    func testAMaskIsRelativeToTheRootEvenWithADirectoryScope() async throws {
        try makeFilterTree()
        let scoped = await found(ProjectSearchFilter(mask: FileMask("src/*.java"), directory: root.appendingPathComponent("src")))
        XCTAssertEqual(scoped, ["src/A.java", "src/ATest.java"])
    }

    func testADirectoryOutsideTheRootIsRefused() async throws {
        try makeFilterTree()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("elsewhere-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try "needle\n".write(to: outside.appendingPathComponent("X.txt"), atomically: true, encoding: .utf8)
        let escaped = await found(ProjectSearchFilter(directory: outside))
        XCTAssertEqual(escaped, [])
        let dotdot = await found(ProjectSearchFilter(directory: root.appendingPathComponent("src/../../")))
        XCTAssertEqual(dotdot, [])
    }

    func testOnlyFilesSearchesExactlyThoseFiles() async throws {
        try makeFilterTree()
        let chosen: Set<URL> = [
            root.appendingPathComponent("Top.kt"), root.appendingPathComponent("docs/notes.md"),
            root.appendingPathComponent("missing.txt"),
            URL(fileURLWithPath: "/etc/hosts")
        ]
        let hits = await found(ProjectSearchFilter(onlyFiles: chosen))
        XCTAssertEqual(hits, ["Top.kt", "docs/notes.md"], "A missing file and one outside the root are dropped")
        let masked = await found(ProjectSearchFilter(mask: FileMask("*.md"), onlyFiles: chosen))
        XCTAssertEqual(masked, ["docs/notes.md"])
    }

    func testAnInvalidMaskFindsNothing() async throws {
        try makeFilterTree()
        let hits = await found(ProjectSearchFilter(mask: FileMask("*.java, a**b")))
        XCTAssertEqual(hits, [])
    }
}


/// Unsaved buffers searched in place of the disk (audit:
/// `docs/audit/core-editor/evidence/unsaved-project-search-fixture.swift`: no hit for a match only in
/// the buffer, and a hit for one removed only from the buffer).
final class ProjectSearchOverlayTests: XCTestCase {
    private var root: URL!
    private let engine = ProjectSearchEngine()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-search-overlay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testAMatchOnlyInTheUnsavedBufferIsFoundWithItsLineAndColumn() async throws {
        let file = try write("example.txt", "baseline\n")
        let overlay = [file.standardizedFileURL.path: "first\n  é unsavedneedle\n"]
        let hits = await engine.search(WorkspaceSearchQuery(text: "unsavedneedle"), in: root, overlays: overlay)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.line, 1)
        XCTAssertEqual(hits.first?.column, 4)
        XCTAssertEqual(hits.first?.preview, "  é unsavedneedle")
        XCTAssertEqual(hits.first?.range.start.utf16Offset, 10)
    }

    func testAMatchRemovedOnlyFromTheBufferIsNotReported() async throws {
        let file = try write("example.txt", "unsavedneedle\n")
        let none = await engine.search(WorkspaceSearchQuery(text: "unsavedneedle"), in: root,
                                       overlays: [file.standardizedFileURL.path: "removed\n"])
        XCTAssertEqual(none, [])
        let disk = await engine.search(WorkspaceSearchQuery(text: "unsavedneedle"), in: root)
        XCTAssertEqual(disk.count, 1, "without the overlay the disk still has it")
    }

    func testOverlaysStillFollowTheMaskAndOtherFilesComeFromDisk() async throws {
        let swift = try write("a.swift", "nothing\n")
        let text = try write("b.txt", "needle on disk\n")
        let filter = ProjectSearchFilter(mask: FileMask("*.txt"))
        let hits = await engine.search(
            WorkspaceSearchQuery(text: "needle"), in: root, filter: filter,
            overlays: [swift.standardizedFileURL.path: "needle in an excluded file\n"]
        )
        XCTAssertEqual(hits.map(\.url.lastPathComponent), [text.lastPathComponent])
    }

    func testRegexAndCaseSensitivityApplyToTheOverlay() async throws {
        let file = try write("r.txt", "x\n")
        let overlays = [file.standardizedFileURL.path: "Alpha1 alpha2\n"]
        let regex = await engine.search(WorkspaceSearchQuery(text: "alpha\\d", isCaseSensitive: true, useRegularExpression: true),
                                        in: root, overlays: overlays)
        XCTAssertEqual(regex.map(\.column), [7])
    }

    func testAnEmptyOverlayIsSearchedAsEmpty() async throws {
        let file = try write("e.txt", "needle\n")
        let hits = await engine.search(WorkspaceSearchQuery(text: "needle"), in: root,
                                       overlays: [file.standardizedFileURL.path: ""])
        XCTAssertEqual(hits, [])
    }
}
