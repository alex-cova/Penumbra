import EditorIntelligence
import Foundation
import XCTest
@testable import JavaIntelligence

/// The project walks that feed indexes and batch inspections leave out ``ExcludedSourceFolders``.
final class ExcludedSourceFoldersTests: XCTestCase {
    private var root: URL!
    private var owner: String { root.path }

    override func setUpWithError() throws {
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("excluded-sources-\(UUID().uuidString)")
        for file in ["src/Keep.java", "generated/Drop.java", "generated/deep/Drop2.java", "generated-not/Keep2.java"] {
            let url = created.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("class \(url.deletingPathExtension().lastPathComponent) {}\n".utf8).write(to: url)
        }
        root = created
    }

    override func tearDownWithError() throws {
        ExcludedSourceFolders.shared.set([], owner: owner)
        try? FileManager.default.removeItem(at: root)
    }

    private func exclude(_ relative: String) {
        ExcludedSourceFolders.shared.set([root.appendingPathComponent(relative).path], owner: owner)
    }

    private func names(_ urls: [URL]) -> [String] {
        urls.map(\.lastPathComponent).sorted()
    }

    private let everything = ["Drop.java", "Drop2.java", "Keep.java", "Keep2.java"]
    private let kept = ["Keep.java", "Keep2.java"]

    func testBothJavaWalksSkipExcludedFolders() throws {
        exclude("generated")
        XCTAssertEqual(names(SourceRoot(directory: root).javaFileURLs()), kept)
        let scanned = try XCTUnwrap(JavaSourceStampScan.javaFiles(in: root))
        XCTAssertEqual(scanned.map { ($0.relativePath as NSString).lastPathComponent }.sorted(), kept)
    }

    func testASourceRootInsideAnExcludedFolderIsEmpty() throws {
        exclude("generated")
        let inner = root.appendingPathComponent("generated/deep")
        XCTAssertEqual(SourceRoot(directory: inner).javaFileURLs(), [])
        XCTAssertEqual(try XCTUnwrap(JavaSourceStampScan.javaFiles(in: inner)).count, 0)
    }

    func testTheStampChangesSoAStoredIndexIsReadAgain() {
        let source = SourceRoot(directory: root)
        let before = source.stamp
        exclude("generated")
        XCTAssertNotEqual(source.stamp, before)
        XCTAssertEqual(source.stamp, source.stamp)
        ExcludedSourceFolders.shared.set([], owner: owner)
        XCTAssertEqual(source.stamp, before)
    }

    func testOneProjectsListLeavesAnothersAlone() {
        let folders = ExcludedSourceFolders()
        folders.set(["/a/x"], owner: "/a")
        folders.set(["/b/y"], owner: "/b")
        folders.set([], owner: "/b")
        XCTAssertTrue(folders.contains("/a/x/File.java"))
        XCTAssertFalse(folders.contains("/a/x-not/File.java"))
        XCTAssertFalse(folders.contains("/b/y"))
    }

    func testTheSharedSourceFileIndexWalkSkipsThemAndTakingThemOffBringsThemBack() throws {
        for name in ["src/a.ts", "generated/b.ts"] {
            try Data("export const x = 1\n".utf8).write(to: root.appendingPathComponent(name))
        }
        exclude("generated")
        let configuration = SourceFileIndex<String>.Configuration(
            skipDirectories: [],
            maxBytes: 1_000,
            isSourceFile: { $0.pathExtension == "ts" },
            isSkipped: { _ in false },
            parse: { source, _ in source }
        )
        XCTAssertEqual(names(SourceFileIndex<String>.enumerate(root: root, configuration: configuration)), ["a.ts"])
        ExcludedSourceFolders.shared.set([], owner: owner)
        XCTAssertEqual(names(SourceRoot(directory: root).javaFileURLs()), everything)
    }
}
