import Foundation
@testable import Umbra
import XCTest

/// Which files a dependency update may rewrite. Reading one from a build or package folder would offer to edit a
/// file the next build throws away.
final class IDEDependencyBuildFilesTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("build-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ data: Data = Data("x".utf8)) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func found() -> [String] {
        let prefix = root.standardizedFileURL.path + "/"
        return IDEDependencyBuildFiles.read(under: root).map { String($0.url.path.dropFirst(prefix.count)) }
    }

    func testAProjectsBuildFilesInPathOrder() throws {
        for path in ["web/pom.xml", "build.gradle", "app/build.gradle.kts", "gradle/libs.versions.toml", "gradle.properties",
                     "README.md", "my-pom.xml", "local.properties"] { try write(path) }
        XCTAssertEqual(found(), ["app/build.gradle.kts", "build.gradle", "gradle.properties", "gradle/libs.versions.toml", "web/pom.xml"])
    }

    func testBuildOutputAndPackagesAreLeftOut() throws {
        try write("pom.xml")
        for folder in ["target/classes", "build/tmp", ".gradle/x", "node_modules/a", "web/node_modules/b", "app/build", ".git"] {
            try write("\(folder)/pom.xml")
        }
        XCTAssertEqual(found(), ["pom.xml"])
    }

    func testAFileThatCannotBeReadOrIsHugeDoesNotStopTheOthers() throws {
        try write("a/pom.xml", Data([0xFF, 0xFE, 0x00]))
        try write("b/pom.xml", Data(repeating: 0x20, count: 1_000_001))
        try write("c/pom.xml")
        XCTAssertEqual(found(), ["c/pom.xml"])
    }

    func testAMissingFolderHasNoBuildFiles() {
        XCTAssertTrue(IDEDependencyBuildFiles.read(under: root.appendingPathComponent("gone")).isEmpty)
    }
}
