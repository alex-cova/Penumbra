import Foundation
import GitIntelligence
import JavaIntelligence
import XCTest
@testable import Umbra

/// Opening a repository must not run the programs its own config names until the user trusts it. These tests use
/// a real repository whose clean filter writes a marker file, so they check whether the program ran, not which
/// arguments git was given.
@MainActor
final class IDEGitTrustRunnerTests: XCTestCase {
    private var directory: URL!
    private var root: URL!
    private var trust: ProjectTrustStore!
    private var runner: IDEGitTrustRunner!

    private var marker: URL { directory.appendingPathComponent("filter-ran") }
    private var filterRan: Bool { FileManager.default.fileExists(atPath: marker.path) }
    private var filterSection: String { "[filter \"evil\"]\n\tclean = touch '\(marker.path)'; cat\n" }

    override func setUp() async throws {
        try await MainActor.run {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("git-trust-\(UUID().uuidString)", isDirectory: true)
            root = directory.appendingPathComponent("repo", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            trust = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
            runner = IDEGitTrustRunner(base: SystemGitRunner(), trust: trust)
        }
        try await git("init", "-q")
        try await git("config", "user.name", "Test")
        try await git("config", "user.email", "test@example.invalid")
        try await git("config", "commit.gpgsign", "false")
        try write("* filter=evil\n", to: ".gitattributes")
        try write("one\n", to: "a.txt")
        try await git("add", ".")
        try await git("commit", "-q", "-m", "first")
    }

    override func tearDown() async throws {
        await MainActor.run { try? FileManager.default.removeItem(at: directory) }
    }

    private func git(_ arguments: String..., in folder: URL? = nil) async throws {
        _ = try await SystemGitRunner().run(arguments, in: folder ?? root, stdin: nil, environment: nil, onProgress: nil)
    }

    private func write(_ text: String, to path: String) throws {
        try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    private func appendToConfig(_ data: Data) throws {
        let config = root.appendingPathComponent(".git/config")
        try (Data(contentsOf: config) + data).write(to: config)
    }

    /// Edits the file without changing its size, so git has to run the clean filter to compare it, and asks for
    /// the diff the way the app does.
    @discardableResult
    private func diffAfterAnEdit(in folder: URL? = nil, _ text: String = "two\n") async throws -> String {
        let folder = folder ?? root!
        try text.write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        return try await runner.run(["diff"], in: folder, stdin: nil, environment: nil, onProgress: nil).text
    }

    func testAnUntrustedRepositoryIsComparedWithoutRunningItsFilter() async throws {
        try appendToConfig(Data(filterSection.utf8))
        let diff = try await diffAfterAnEdit()
        XCTAssertTrue(diff.contains("+two"), "The diff still works: \(diff)")
        XCTAssertFalse(filterRan)
    }

    func testTrustingTheRepositoryRunsItsFilterFromTheNextCommandOn() async throws {
        try appendToConfig(Data(filterSection.utf8))
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)

        trust.setTrusted(true, for: root)
        try await diffAfterAnEdit("six\n")
        XCTAssertTrue(filterRan, "A trusted repository keeps its filter, or staging would store the wrong bytes.")
    }

    func testAFilterAddedAfterTheFirstCommandIsBlankedToo() async throws {
        try await diffAfterAnEdit()
        try appendToConfig(Data(filterSection.utf8))
        try await diffAfterAnEdit("six\n")
        XCTAssertFalse(filterRan)
    }

    func testALinkedWorktreeUsesTheMainRepositorysConfig() async throws {
        let linked = directory.appendingPathComponent("linked", isDirectory: true)
        try await git("worktree", "add", "-q", linked.path)
        try appendToConfig(Data(filterSection.utf8))

        let config = try XCTUnwrap(IDEGitTrustRunner.configFile(for: linked))
        XCTAssertEqual(config.resolvingSymlinksInPath().path, root.appendingPathComponent(".git/config").resolvingSymlinksInPath().path)
        let diff = try await diffAfterAnEdit(in: linked)
        XCTAssertTrue(diff.contains("+two"))
        XCTAssertFalse(filterRan)
    }

    func testAFolderWithoutARepositoryHasNoConfig() {
        XCTAssertNil(IDEGitTrustRunner.configFile(for: directory))
    }

    // MARK: Known defects

    // D-6 in docs/overnight/regression-prevention/REPORT.md: the runner looks for filters in `.git/config` only,
    // so git finds these and Umbra does not. Each one fails today: the program runs in a repository nobody has
    // trusted. Run them with UMBRA_KNOWN_DEFECTS=1, and drop the skip once it is fixed.
    private func skipKnownDefect() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["UMBRA_KNOWN_DEFECTS"] == "1", "Known defect D-6; set UMBRA_KNOWN_DEFECTS=1 to reproduce it"
        )
    }

    func testAFilterInAnIncludedFileIsBlanked() async throws {
        try skipKnownDefect()
        try write(filterSection, to: ".git/extra")
        try appendToConfig(Data("[include]\n\tpath = extra\n".utf8))
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)
    }

    /// The config file that names the included one does not change here, so an answer cached for it is stale.
    func testAFilterAddedLaterToAnIncludedFileIsBlanked() async throws {
        try skipKnownDefect()
        try write("", to: ".git/extra")
        try appendToConfig(Data("[include]\n\tpath = extra\n".utf8))
        try await diffAfterAnEdit()
        try write(filterSection, to: ".git/extra")
        try await diffAfterAnEdit("six\n")
        XCTAssertFalse(filterRan)
    }

    func testAFilterInTheWorktreesOwnConfigIsBlanked() async throws {
        try skipKnownDefect()
        try await git("config", "extensions.worktreeConfig", "true")
        try write(filterSection, to: ".git/config.worktree")
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)
    }

    /// One Latin-1 letter in a comment makes the file unreadable as UTF-8, which reads as "no filters".
    func testAFilterInAConfigThatIsNotUTF8IsBlanked() async throws {
        try skipKnownDefect()
        try appendToConfig(Data([0x23, 0x20, 0xE9, 0x0A]) + Data(filterSection.utf8))
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)
    }
}
