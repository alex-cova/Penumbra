import Foundation
@testable import Umbra
import XCTest

/// The consent that lets a language server run in a folder. A wrong "yes" starts a program in a project the user
/// never allowed.
final class IDELanguageServerTrustTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var directory: URL!
    private var trust: IDELanguageServerTrust!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("server-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        trust = IDELanguageServerTrust(directory: directory.appendingPathComponent("support"), fileName: "a.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testConsentIsForOneFolderAndOneServerAndIsRemembered() {
        let project = directory.appendingPathComponent("project")
        XCTAssertFalse(trust.isTrusted(project))
        trust.trust(project)

        let relaunched = IDELanguageServerTrust(directory: trust.directory, fileName: "a.json")
        XCTAssertTrue(relaunched.isTrusted(project))
        XCTAssertFalse(relaunched.isTrusted(project.appendingPathComponent("nested")))
        XCTAssertFalse(relaunched.isTrusted(directory))
        XCTAssertFalse(relaunched.isTrusted(directory.appendingPathComponent("project-2")))
        XCTAssertFalse(IDELanguageServerTrust(directory: trust.directory, fileName: "b.json").isTrusted(project))
    }

    func testASecondFolderDoesNotDropTheFirst() {
        let folders = ["one", "two"].map { directory.appendingPathComponent($0) }
        folders.forEach(trust.trust)
        XCTAssertEqual(folders.map(trust.isTrusted), [true, true])
    }

    /// A link is judged by where it leads, so pointing a trusted name at another project does not carry the consent over.
    func testALinkIsJudgedByItsTarget() throws {
        let manager = FileManager.default
        let good = directory.appendingPathComponent("good"), other = directory.appendingPathComponent("other")
        let link = directory.appendingPathComponent("current")
        for folder in [good, other] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        try manager.createSymbolicLink(at: link, withDestinationURL: good)
        trust.trust(link)
        XCTAssertTrue(trust.isTrusted(good))

        try manager.removeItem(at: link)
        try manager.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertFalse(trust.isTrusted(link))
    }

    func testADamagedFileTrustsNothingAndCanBeWrittenAgain() throws {
        let project = directory.appendingPathComponent("project")
        trust.trust(project)
        try Data("[\"/\", ".utf8).write(to: trust.directory.appendingPathComponent("a.json"))
        XCTAssertFalse(trust.isTrusted(project))
        trust.trust(project)
        XCTAssertTrue(trust.isTrusted(project))
    }
}
