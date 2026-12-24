import Foundation
import GitIntelligence
import JavaIntelligence
@testable import Umbra
import XCTest

/// Opening a repository must not run the programs its own config names until the user trusts it. These tests use
/// a real repository whose clean filter writes a marker file, so they check whether the program ran, not which
/// arguments git was given.
@MainActor
final class IDEGitTrustRunnerTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var directory: URL!
    private var root: URL!
    private var trust: ProjectTrustStore!
    private var runner: IDEGitTrustRunner!
    // swiftlint:enable implicitly_unwrapped_optional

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

        let diff = try await diffAfterAnEdit(in: linked)
        XCTAssertTrue(diff.contains("+two"))
        XCTAssertFalse(filterRan)
    }

    // MARK: Filters outside `.git/config`

    func testAFilterInAnIncludedFileIsBlanked() async throws {
        try write(filterSection, to: ".git/extra")
        try appendToConfig(Data("[include]\n\tpath = extra\n".utf8))
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)
    }

    /// The config file that names the included one does not change here, so an answer cached for it is stale.
    func testAFilterAddedLaterToAnIncludedFileIsBlanked() async throws {
        try write("", to: ".git/extra")
        try appendToConfig(Data("[include]\n\tpath = extra\n".utf8))
        try await diffAfterAnEdit()
        try write(filterSection, to: ".git/extra")
        try await diffAfterAnEdit("six\n")
        XCTAssertFalse(filterRan)
    }

    func testAFilterInTheWorktreesOwnConfigIsBlanked() async throws {
        try await git("config", "extensions.worktreeConfig", "true")
        try write(filterSection, to: ".git/config.worktree")
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)
    }

    /// One Latin-1 letter in a comment makes the file unreadable as UTF-8, which reads as "no filters".
    func testAFilterInAConfigThatIsNotUTF8IsBlanked() async throws {
        try appendToConfig(Data([0x23, 0x20, 0xE9, 0x0A]) + Data(filterSection.utf8))
        try await diffAfterAnEdit()
        XCTAssertFalse(filterRan)
    }

    func testAFilterInASubmoduleIsBlanked() async throws {
        let library = directory.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try await git("init", "-q", in: library)
        try "* filter=evil\n".write(to: library.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try "one\n".write(to: library.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await git("add", ".", in: library)
        try await git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                      "commit", "-q", "-m", "first", in: library)
        try await git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", library.path, "sub")
        let config = root.appendingPathComponent(".git/modules/sub/config")
        try (Data(contentsOf: config) + Data(filterSection.utf8)).write(to: config)

        try write("two\n", to: "sub/b.txt")
        let status = try await runner.run(["status", "--porcelain"], in: root, stdin: nil, environment: nil, onProgress: nil).text
        XCTAssertTrue(status.contains("sub"), status)
        XCTAssertFalse(filterRan)
    }

    /// The Git console hides queries by their first argument and shows the rest as the user would type them.
    func testTheCommandItselfIsPassedOnUnchanged() async throws {
        let recorder = RecordingObserver()
        let runner = IDEGitTrustRunner(base: SystemGitRunner(observer: recorder), trust: trust)
        _ = try await runner.run(["--no-optional-locks", "status"], in: root, stdin: nil, environment: nil, onProgress: nil)
        _ = try await runner.run(["add", "a.txt"], in: root, stdin: nil, environment: nil, onProgress: nil)
        XCTAssertEqual(recorder.shown, ["git add a.txt"])
    }
}

private final class RecordingObserver: GitCommandObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [GitCommandRecord] = []

    var shown: [String] { lock.withLock { records.filter { !$0.isReadOnly }.map(\.commandLine) } }

    func gitCommandFinished(_ record: GitCommandRecord) {
        lock.withLock { records.append(record) }
    }
}
