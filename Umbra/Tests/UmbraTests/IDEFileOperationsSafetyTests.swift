import Foundation
@testable import Umbra
import XCTest

/// Renames and placeholder removal that fail half way, or meet a file somebody else changed, leave
/// every file where the user can find it.
final class IDEFileOperationsSafetyTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var root: URL!
    private var operations: IDEFileOperations!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("file-ops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        operations = IDEFileOperations(rootURL: root)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    }

    func testCaseOnlyRename() throws {
        let file = try operations.createFile(in: root, name: "readme.md")
        try operations.rename(file, to: "README.md")
        XCTAssertEqual(try names(), ["README.md"])
    }

    func testCaseOnlyRenameOntoAnotherFileIsRefused() throws {
        let file = try operations.createFile(in: root, name: "readme.md")
        let other = root.appendingPathComponent("README.md")
        try XCTSkipIf(FileManager.default.fileExists(atPath: other.path), "needs a case-sensitive volume")
        try Data("other".utf8).write(to: other)
        XCTAssertThrowsError(try operations.rename(file, to: "README.md"))
        XCTAssertEqual(try names(), ["README.md", "readme.md"], "nothing moved, nothing under a hidden name")
        XCTAssertEqual(try Data(contentsOf: other), Data("other".utf8))
    }

    func testANameWithASlashIsRefused() throws {
        let file = try operations.createFile(in: root, name: "a.txt")
        try operations.createDirectory(in: root, name: "sub")
        XCTAssertThrowsError(try operations.rename(file, to: "sub/a.txt"))
        XCTAssertEqual(try names(), ["a.txt", "sub"])
    }

    func testPlaceholderIsRemovedOnlyWhileEmpty() throws {
        let file = try operations.createFile(in: root, name: "untitled")
        try operations.discardPlaceholder(file)
        XCTAssertEqual(try names(), [])

        let written = try operations.createFile(in: root, name: "untitled")
        try Data("someone wrote this".utf8).write(to: written)
        try operations.discardPlaceholder(written)
        let folder = try operations.createDirectory(in: root, name: "untitled folder")
        try Data().write(to: folder.appendingPathComponent("file"))
        try operations.discardPlaceholder(folder)
        XCTAssertEqual(try names(), ["untitled", "untitled folder"])
    }
}
