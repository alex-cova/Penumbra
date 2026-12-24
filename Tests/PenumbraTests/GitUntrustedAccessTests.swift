import GitIntelligence
import XCTest

/// Runs every command the way a host runs it in a repository nobody has trusted.
struct GitUntrustedTestRunner: GitRunning {
    func run(
        _ arguments: [String], in directory: URL, stdin: Data?, environment: [String: String]?,
        onProgress: GitProgressHandler?
    ) async throws -> GitOutput {
        let base = SystemGitRunner()
        var variables = environment ?? [:]
        if !GitUntrustedAccess.needsNoProtection(arguments) {
            let access = try await GitUntrustedAccess.inspect(directory, runner: base, environment: environment)
            variables.merge(access.environment) { _, protection in protection }
        }
        return try await base.run(arguments, in: directory, stdin: stdin, environment: variables, onProgress: onProgress)
    }
}

/// The ways a repository's own files make git start a program on a plain read, each with a real
/// repository whose program leaves a marker file. Every test first shows that plain git runs it.
final class GitUntrustedAccessTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var base: URL!
    private var root: URL!
    // swiftlint:enable implicitly_unwrapped_optional
    private let plain = SystemGitRunner()
    private let guarded = GitUntrustedTestRunner()

    private var marker: URL { base.appendingPathComponent("ran") }

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath))
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-access-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        root = base.appendingPathComponent("repo", isDirectory: true)
        try await makeRepository(at: root)
    }

    override func tearDown() async throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func git(_ arguments: String..., in folder: URL? = nil) async throws {
        _ = try await plain.run(arguments, in: folder ?? root)
    }

    private func makeRepository(at folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await git("init", "-q", "-b", "main", in: folder)
        for (key, value) in [("user.name", "T"), ("user.email", "t@example.invalid"), ("commit.gpgsign", "false")] {
            try await git("config", key, value, in: folder)
        }
        try "one\n".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await git("add", ".", in: folder)
        try await git("commit", "-qm", "first", in: folder)
    }

    /// An executable that leaves the marker and passes its input on, or fails at once: git holds the
    /// input of a fetch program open, so one that reads it would wait for ever.
    private func program(at url: URL? = nil, failing: Bool = false) throws -> String {
        let url = url ?? base.appendingPathComponent("program.sh")
        try "#!/bin/sh\ntouch '\(marker.path)'\n\(failing ? "exit 1" : "cat")\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func append(_ data: Data, to path: String, in folder: URL? = nil) throws {
        let file = (folder ?? root).appendingPathComponent(path)
        try (Data(contentsOf: file) + data).write(to: file)
    }

    private func takeMarker() -> Bool {
        defer { try? FileManager.default.removeItem(at: marker) }
        return FileManager.default.fileExists(atPath: marker.path)
    }

    private func assertOnlyPlainGitRunsTheProgram(
        _ arguments: [String], in folder: URL? = nil, before: () throws -> Void = {}, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try before()
        _ = takeMarker()
        _ = try? await guarded.run(arguments, in: folder ?? root)
        XCTAssertFalse(takeMarker(), "ran the repository's program", file: file, line: line)
        try before()
        _ = try? await plain.run(arguments, in: folder ?? root)
        XCTAssertTrue(takeMarker(), "control: plain git runs the program", file: file, line: line)
    }

    /// Names that are easy to lose on the way: a "=", none at all, dots, a combining mark after the
    /// dot, and two spellings of one letter that `String` takes for equal.
    func testAFilterIsSwitchedOffWhateverItsName() async throws {
        let script = try program()
        try "two\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let original = try Data(contentsOf: root.appendingPathComponent(".git/config"))
        for name in ["a=b", "", "a.b", "\u{301}x", "e\u{301}", "\u{E9}"] {
            // The other spelling is there too, so one entry must not stand for both.
            let sections = [name, "e\u{301}", "\u{E9}"].map { "[filter \"\($0)\"]\n\tclean = \(script)\n" }.joined()
            try (original + Data(sections.utf8)).write(to: root.appendingPathComponent(".git/config"))
            try "a.txt filter=\(name)\n".write(to: root.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
            try await assertOnlyPlainGitRunsTheProgram(["diff"])
        }
    }

    func testARepositoryWhoseFilterCannotBeSwitchedOffIsNotRead() async throws {
        let script = try program()
        let section = Data("[filter \"".utf8) + Data([0xE9]) + Data("\"]\n\tclean = \(script)\n".utf8)
        try append(section, to: ".git/config")
        try (Data("a.txt filter=".utf8) + Data([0xE9, 0x0A])).write(to: root.appendingPathComponent(".git/info/attributes"))
        try "two\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await assertOnlyPlainGitRunsTheProgram(["diff"])
        do {
            _ = try await guarded.run(["diff"], in: root)
            XCTFail("the command must fail")
        } catch GitError.invalidRequest(let message) {
            XCTAssertTrue(message.contains("filter."), message)
        }
    }

    func testTheHookThatFollowsAnIndexRefreshDoesNotRun() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        _ = try program(at: root.appendingPathComponent(".git/hooks/post-index-change"))
        let file = root.appendingPathComponent("a.txt").path
        var age = 1_000.0
        try await assertOnlyPlainGitRunsTheProgram(["--no-optional-locks", "diff"]) {
            age += 1_000
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: file)
        }
    }

    func testTheSignatureProgramDoesNotRun() async throws {
        let script = try program()
        let tree = try await plain.run(["rev-parse", "HEAD^{tree}"], in: root).text.trimmingCharacters(in: .newlines)
        let signed = "tree \(tree)\nauthor T <t@e> 1 +0000\ncommitter T <t@e> 1 +0000\n"
            + "gpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----\n\nsigned\n"
        let hash = try await plain.run(["hash-object", "-t", "commit", "-w", "--stdin"], in: root, stdin: Data(signed.utf8), environment: nil)
        try await git("update-ref", "HEAD", hash.text.trimmingCharacters(in: .newlines))
        try await git("config", "log.showSignature", "true")
        for key in ["gpg.program", "gpg.openpgp.program"] {
            try await git("config", key, script)
            try await assertOnlyPlainGitRunsTheProgram(["show", "HEAD"])
            try await assertOnlyPlainGitRunsTheProgram(["log", "--format=%H"])
            try await git("config", "--unset", key)
        }
    }

    func testAMissingObjectIsNotFetchedThroughTheRepositorysProgram() async throws {
        let blob = try await plain.run(["rev-parse", "HEAD:a.txt"], in: root).text.trimmingCharacters(in: .newlines)
        try "two\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: root.appendingPathComponent(".git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))"))
        for (key, value) in [
            ("core.repositoryformatversion", "1"), ("extensions.partialClone", "origin"), ("remote.origin.promisor", "true"),
            ("remote.origin.url", base.path), ("remote.origin.uploadpack", try program(failing: true))
        ] { try await git("config", key, value) }
        try await assertOnlyPlainGitRunsTheProgram(["diff"])
    }

    /// Such a folder can arrive in an ordinary clone, because it holds nothing called `.git`.
    func testAFolderThatIsItselfAGitDirectoryIsCovered() async throws {
        let script = try program()
        let folder = base.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent(".git"), to: folder)
        let config = folder.appendingPathComponent("config").path
        try await git("config", "--file", config, "core.bare", "false")
        try await git("config", "--file", config, "core.worktree", ".")
        try await git("config", "--file", config, "filter.evil.clean", script)
        try "* filter=evil\n".write(to: folder.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try "two\n".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await assertOnlyPlainGitRunsTheProgram(["status", "--porcelain"], in: folder)
    }

    func testAFolderInsideTheRepositoryIsCovered() async throws {
        try await git("config", "filter.evil.clean", try program())
        try "* filter=evil\n".write(to: root.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        try "two\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await assertOnlyPlainGitRunsTheProgram(["status", "--porcelain"], in: folder)
    }

    /// Submodules two levels down, the inner one with an included file; nothing in `.gitmodules` or
    /// the outer config points at them.
    func testNestedSubmodulesAreCoveredAndListed() async throws {
        let script = try program()
        let outer = root.appendingPathComponent("outer", isDirectory: true)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await makeRepository(at: inner)
        try await makeRepository(at: outer)
        try await git("add", "outer")
        try append(Data("[include]\n\tpath = extra\n".utf8), to: ".git/config", in: inner)
        try "[filter \"deep\"]\n\tclean = \(script)\n".write(to: inner.appendingPathComponent(".git/extra"), atomically: true, encoding: .utf8)
        try "* filter=deep\n".write(to: inner.appendingPathComponent(".git/info/attributes"), atomically: true, encoding: .utf8)
        try "two\n".write(to: inner.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await assertOnlyPlainGitRunsTheProgram(["status", "--porcelain"])

        let found = await GitRepository.discover(from: root)
        let exposure = try await XCTUnwrap(found).executableExposure()
        XCTAssertEqual(exposure, [GitExecutableExposure(kind: .configuration, name: "filter.deep.clean (in outer/inner)")])
    }

    func testAnswersAreKeptOnlyWhileTheFilesTheyCameFromAreUnchanged() async throws {
        let first = try await GitUntrustedAccess.inspect(root, runner: plain)
        XCTAssertTrue(first.isCurrent)
        try await git("config", "extensions.worktreeConfig", "true")
        XCTAssertFalse(first.isCurrent, "config")

        let second = try await GitUntrustedAccess.inspect(root, runner: plain)
        try "[core]\n".write(to: root.appendingPathComponent(".git/config.worktree"), atomically: true, encoding: .utf8)
        XCTAssertFalse(second.isCurrent, "config.worktree")

        let third = try await GitUntrustedAccess.inspect(root, runner: plain)
        XCTAssertTrue(third.isCurrent)
        try await makeRepository(at: root.appendingPathComponent("sub", isDirectory: true))
        try await git("add", "sub")
        XCTAssertFalse(third.isCurrent, "index")

        try append(Data("[include]\n\tpath = extra\n".utf8), to: ".git/config")
        let including = try await GitUntrustedAccess.inspect(root, runner: plain)
        XCTAssertFalse(including.isCurrent, "an included file can change unseen")
    }
}
