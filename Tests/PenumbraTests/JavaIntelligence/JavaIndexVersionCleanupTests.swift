import XCTest
@testable import JavaIntelligence

/// An index format change gives the new version an empty folder; the old one must not stay in the Caches folder for good,
/// and the cleanup must never touch anything but a strictly older `v<number>` beside it.
final class JavaIndexVersionCleanupTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("index-paths-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func make(_ names: [String], under parent: URL) throws {
        for name in names {
            let directory = parent.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "x".write(to: directory.appendingPathComponent("shard.idx"), atomically: true, encoding: .utf8)
        }
    }

    private func contents(_ parent: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []).sorted()
    }

    func testOnlyOlderVersionFoldersBesideTheCurrentOneAreRemoved() throws {
        let index = base.appendingPathComponent("JavaIndex", isDirectory: true)
        try make(["v3", "v4", "v5", "v10", "v5x", "vNext", "notes", "v"], under: index)
        let removed = JavaIndexPaths(root: index.appendingPathComponent("v5")).removeObsoleteVersions()
        XCTAssertEqual(removed, ["v3", "v4"])
        XCTAssertEqual(contents(index), ["notes", "v", "v10", "v5", "v5x", "vNext"], "the current version, newer ones and anything else stay")
    }

    func testARootSomebodyChoseElsewhereIsLeftAlone() throws {
        let custom = base.appendingPathComponent("my-cache", isDirectory: true)
        try make(["v1", "v2", "v5"], under: custom)
        XCTAssertEqual(JavaIndexPaths(root: custom.appendingPathComponent("v5")).removeObsoleteVersions(), [], "the parent is not a JavaIndex folder")
        XCTAssertEqual(contents(custom), ["v1", "v2", "v5"])
        let notAVersion = base.appendingPathComponent("JavaIndex", isDirectory: true)
        try make(["v1"], under: notAVersion)
        XCTAssertEqual(JavaIndexPaths(root: notAVersion.appendingPathComponent("projects")).removeObsoleteVersions(), [])
        XCTAssertEqual(contents(notAVersion), ["v1"])
    }

    func testNothingHappensWhenThereIsNothingOlder() throws {
        let index = base.appendingPathComponent("JavaIndex", isDirectory: true)
        try make(["v5"], under: index)
        XCTAssertEqual(JavaIndexPaths(root: index.appendingPathComponent("v5")).removeObsoleteVersions(), [])
        XCTAssertEqual(contents(index), ["v5"])
        XCTAssertEqual(JavaIndexPaths(root: base.appendingPathComponent("missing/JavaIndex/v5")).removeObsoleteVersions(), [])
    }

    func testTheDefaultRootIsTheCurrentFormatVersion() {
        XCTAssertEqual(JavaIndexPaths.default(bundleIdentifier: "test.bundle").root.lastPathComponent, "v\(JavaIndexShardWriter.formatVersion)")
        XCTAssertEqual(JavaIndexPaths.default(bundleIdentifier: "test.bundle").root.deletingLastPathComponent().lastPathComponent, "JavaIndex")
    }
}
