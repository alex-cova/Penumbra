import Foundation

public enum GitLogScope: Sendable, Hashable {
    case all
    case head
    case branch(String)
}

/// What ``GitRepository/revert(paths:)`` did: `skipped` paths have no committed version and were left alone.
public struct GitRevertResult: Sendable, Equatable {
    public let reverted: [String]
    public let skipped: [String]

    public init(reverted: [String], skipped: [String]) {
        self.reverted = reverted
        self.skipped = skipped
    }
}

/// What ``GitRepository/discoverOutcome(from:runner:network:)`` found.
public enum GitDiscovery: Sendable {
    case repository(GitRepository)
    case notARepository
}

/// Thin, stateless wrapper over the git CLI for one working tree. Every method is one or two git
/// invocations; nothing runs unless the host calls it.
public struct GitRepository: Sendable {
    public let root: URL
    /// The directory holding `HEAD`, `index` and the operation files (`MERGE_HEAD`, `rebase-merge/`).
    /// It is `<root>/.git` for a normal work tree and `.git/worktrees/<name>` for a linked one.
    public let gitDirectory: URL
    let runner: any GitRunning
    /// What network commands (fetch, pull, push, clone) run with.
    public let network: GitNetworkEnvironment
    /// Receives progress lines from commands that report them, when a call passes no handler of its own.
    let progress: GitProgressHandler?

    public init(
        root: URL,
        runner: any GitRunning = SystemGitRunner(),
        network: GitNetworkEnvironment = .batchMode,
        gitDirectory: URL? = nil,
        progress: GitProgressHandler? = nil
    ) {
        self.root = root
        self.runner = runner
        self.network = network
        self.gitDirectory = gitDirectory ?? root.appendingPathComponent(".git", isDirectory: true)
        self.progress = progress
    }

    /// The same repository with another network environment (a host's credential helper).
    public func withNetwork(_ network: GitNetworkEnvironment) -> GitRepository {
        GitRepository(root: root, runner: runner, network: network, gitDirectory: gitDirectory, progress: progress)
    }

    /// The same repository running its commands through `runner`.
    public func withRunner(_ runner: any GitRunning) -> GitRepository {
        GitRepository(root: root, runner: runner, network: network, gitDirectory: gitDirectory, progress: progress)
    }

    /// The same repository reporting the progress of fetch, pull, push and clone to `handler`.
    public func withProgress(_ handler: GitProgressHandler?) -> GitRepository {
        GitRepository(root: root, runner: runner, network: network, gitDirectory: gitDirectory, progress: handler)
    }

    /// Work tree plus the resolved git directory. Linked worktrees do not share an id with main.
    public var id: GitRepositoryID { GitRepositoryID(workTree: root, gitDirectory: gitDirectory) }

    /// The repository containing `directory`, or nil when it is not inside a work tree.
    /// A runner failure is also nil here. Callers that must tell "not a repository" from "git failed"
    /// use ``discoverOutcome(from:runner:network:)``.
    public static func discover(
        from directory: URL,
        runner: any GitRunning = SystemGitRunner(),
        network: GitNetworkEnvironment = .batchMode
    ) async -> GitRepository? {
        guard let outcome = try? await discoverOutcome(from: directory, runner: runner, network: network) else {
            return nil
        }
        if case .repository(let repository) = outcome { return repository }
        return nil
    }

    /// Discover, without turning a git failure into "not a repository".
    /// `.notARepository` is git's own "not a git repository" result. Any other runner error is thrown.
    public static func discoverOutcome(
        from directory: URL,
        runner: any GitRunning = SystemGitRunner(),
        network: GitNetworkEnvironment = .batchMode
    ) async throws -> GitDiscovery {
        let output: GitOutput
        do {
            output = try await runner.run(["rev-parse", "--show-toplevel", "--absolute-git-dir"], in: directory)
        } catch let error as GitError where isNotARepository(error) {
            return .notARepository
        }
        let lines = output.text.split(separator: "\n", omittingEmptySubsequences: true).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let top = lines.first, !top.isEmpty else { return .notARepository }
        let gitDirectory = lines.count > 1
            ? URL(fileURLWithPath: lines[1], isDirectory: true).standardizedFileURL
            : nil
        return .repository(GitRepository(
            root: URL(fileURLWithPath: top).standardizedFileURL,
            runner: runner,
            network: network,
            gitDirectory: gitDirectory
        ))
    }

    private static func isNotARepository(_ error: GitError) -> Bool {
        guard case .failed(_, let stderr, let stdout) = error else { return false }
        let text = stderr.isEmpty ? String(decoding: stdout, as: UTF8.self) : stderr
        // A bare repository and the `.git` folder itself are repositories git cannot use as a work tree.
        return text.contains("not a git repository") || text.contains("not a git work tree")
            || text.contains("must be run in a work tree")
    }

    /// HEAD and the operation in progress, read from disk with no process.
    public func state() -> GitRepositoryState {
        GitRepositoryState.read(gitDirectory: gitDirectory)
    }

    /// `network`'s variables, with `-o BatchMode=yes` added to the user's own ssh command when the
    /// host has no credential helper, so a prompt fails instead of waiting for nobody.
    func networkEnvironment() async -> [String: String] {
        var environment = network.variables
        guard network.failsInsteadOfPrompting, environment["GIT_SSH_COMMAND"] == nil else { return environment }
        var base = ProcessInfo.processInfo.environment["GIT_SSH_COMMAND"] ?? ""
        if base.isEmpty, let out = try? await readOnly(["config", "--get", "core.sshCommand"]) {
            base = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        environment["GIT_SSH_COMMAND"] = (base.isEmpty ? "ssh" : base) + " -o BatchMode=yes"
        return environment
    }

    /// Files under `directory` that a search should open: tracked files, plus untracked files that
    /// `.gitignore`, `.git/info/exclude` and the global excludes file do not hide. Paths are
    /// relative to `directory`, so a project folder inside a larger repository does not see its
    /// siblings. Nil when `directory` is not inside a work tree, or when git cannot answer;
    /// callers then walk the disk with their own ignore list.
    public static func visibleFiles(under directory: URL, runner: any GitRunning = SystemGitRunner()) async -> [String]? {
        guard let repository = await discover(from: directory, runner: runner) else { return nil }
        let root = repository.root.resolvingSymlinksInPath().standardizedFileURL.path
        let project = directory.resolvingSymlinksInPath().standardizedFileURL.path
        guard project == root || project.hasPrefix(root + "/") else { return nil }
        let prefix = project == root ? "" : String(project.dropFirst(root.count + 1))
        return try? await repository.listedFiles(under: prefix)
    }

    /// `git ls-files --cached --others --exclude-standard`, limited to `prefix` (a directory
    /// relative to the repository root, or empty for the whole tree). Results are relative to
    /// `prefix`. `--exclude-standard` is what makes a negated pattern and an info/exclude rule count.
    func listedFiles(under prefix: String) async throws -> [String] {
        var args = ["--literal-pathspecs", "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
        let strip = prefix.isEmpty ? "" : (prefix.hasSuffix("/") ? prefix : prefix + "/")
        if !strip.isEmpty { args += ["--", strip] }
        let out = try await readOnly(args)
        return out.text.split(separator: "\0", omittingEmptySubsequences: true).compactMap { piece in
            let path = String(piece)
            guard !path.isEmpty else { return nil }
            guard !strip.isEmpty else { return path }
            guard path.hasPrefix(strip) else { return nil }
            let relative = String(path.dropFirst(strip.count))
            return relative.isEmpty ? nil : relative
        }
    }

    func readOnly(_ args: [String], stdin: Data? = nil) async throws -> GitOutput {
        try await runner.run(["--no-optional-locks"] + args, in: root, stdin: stdin, environment: nil)
    }

    // MARK: - Queries

    /// The commit id HEAD names, or nil on an unborn branch. One `rev-parse`; a branch moves under the
    /// same name when it is committed to, so this is what tells a host that HEAD moved.
    public func headCommit() async -> String? {
        guard let out = try? await readOnly(["rev-parse", "-q", "--verify", "HEAD"]) else { return nil }
        let id = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    public func currentBranch() async -> String? {
        if let out = try? await readOnly(["symbolic-ref", "--short", "-q", "HEAD"]) {
            let name = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        if let out = try? await readOnly(["rev-parse", "--short", "HEAD"]) {
            let sha = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sha.isEmpty { return sha }
        }
        return nil
    }

    /// The current branch against its upstream, from the remote-tracking ref as last fetched (nothing
    /// touches the network). Nil when the branch has no upstream.
    public func syncStatus(commitLimit: Int = 50) async -> GitSyncStatus? {
        guard let upstreamOut = try? await readOnly(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]),
              case let upstream = upstreamOut.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !upstream.isEmpty,
              let countsOut = try? await readOnly(["rev-list", "--left-right", "--count", "HEAD...@{u}"])
        else { return nil }
        let counts = countsOut.text.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard counts.count == 2 else { return nil }
        let (ahead, behind) = (counts[0], counts[1])
        var outgoing: [GitCommit] = []
        var incoming: [GitCommit] = []
        if ahead > 0 || behind > 0 {
            let remotes = await remotes()
            func commits(_ range: String) async -> [GitCommit] {
                let args = ["log", "--date-order", "--format=" + GitLogParser.format, "-n", "\(commitLimit)", range, "--"]
                guard let out = try? await readOnly(args) else { return [] }
                return GitLogParser.parse(out.text, remotes: remotes)
            }
            if ahead > 0 { outgoing = await commits("@{u}..HEAD") }
            if behind > 0 { incoming = await commits("HEAD..@{u}") }
        }
        return GitSyncStatus(upstream: upstream, ahead: ahead, behind: behind, outgoing: outgoing, incoming: incoming)
    }

    /// The commits a push would send and a pull would bring, when the caller already knows the counts.
    /// Empty when there is no upstream. Does not recompute ahead/behind.
    public func upstreamCommitLists(limit: Int = 50) async -> (outgoing: [GitCommit], incoming: [GitCommit]) {
        let remotes = await remotes()
        func commits(_ range: String) async -> [GitCommit] {
            let args = ["log", "--date-order", "--format=" + GitLogParser.format, "-n", "\(limit)", range, "--"]
            guard let out = try? await readOnly(args) else { return [] }
            return GitLogParser.parse(out.text, remotes: remotes)
        }
        async let outgoing = commits("@{u}..HEAD")
        async let incoming = commits("HEAD..@{u}")
        return await (outgoing, incoming)
    }

    /// Porcelain status. `includingIgnored` adds `--ignored`, which the default omits.
    public func status(includingIgnored: Bool = false) async throws -> [GitStatusEntry] {
        var args = ["status", "--porcelain=v1", "-z", "--untracked-files=normal"]
        if includingIgnored { args.append("--ignored") }
        let out = try await readOnly(args)
        return GitStatusParser.parse(out.stdout)
    }

    /// Paths git ignores, repository-relative, with a trailing `/` on a directory that is ignored as a
    /// whole: the same set as `status --ignored`'s `!!` entries. It lists the ignore matches from the
    /// index and the exclude rules instead of running status over every untracked tree, which on a
    /// large checkout is the difference between tens of milliseconds and a second or two.
    public func ignoredPaths() async throws -> [String] {
        let out = try await readOnly(["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"])
        return out.text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
    }

    public func remotes() async -> Set<String> {
        guard let out = try? await readOnly(["remote"]) else { return [] }
        return Set(out.text.split(separator: "\n").map { String($0) })
    }

    public func branches() async throws -> [GitRef] {
        let out = try await readOnly(["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes"])
        var refs: [GitRef] = []
        for line in out.text.split(separator: "\n") {
            if line.hasPrefix("refs/heads/") {
                refs.append(GitRef(name: String(line.dropFirst("refs/heads/".count)), kind: .localBranch))
            } else if line.hasPrefix("refs/remotes/") {
                let name = String(line.dropFirst("refs/remotes/".count))
                if name.hasSuffix("/HEAD") { continue }
                refs.append(GitRef(name: name, kind: .remoteBranch))
            }
        }
        return refs
    }

    /// - Parameter path: a file to follow through renames, relative to the repository root. The
    ///   log then holds only the commits that touched it, so its graph lanes would dangle.
    ///   - paths: files or folders (relative to the root) the commits must touch; no rename following.
    ///   - since, until: the commit date window.
    public func log(
        scope: GitLogScope = .all, grep: String? = nil, author: String? = nil, path: String? = nil,
        paths: [String] = [], since: Date? = nil, until: Date? = nil, skip: Int = 0, limit: Int = 500
    ) async throws -> [GitCommit] {
        var args = ["log", "--date-order", "--format=" + GitLogParser.format, "--skip=\(skip)", "-n", "\(limit)"]
        if path != nil { args.append("--follow") }
        if let since { args.append("--since=\(Int(since.timeIntervalSince1970))") }
        if let until { args.append("--until=\(Int(until.timeIntervalSince1970))") }
        if let grep, !grep.isEmpty { args += ["--grep=\(grep)", "-i"] }
        if let author, !author.isEmpty { args.append("--author=\(author)") }
        switch scope {
        case .all: args += ["--exclude=refs/umbra/*", "--all", "--decorate=short", "--decorate-refs-exclude=refs/umbra/*"]
        case .head: args += ["HEAD", "--decorate=short", "--decorate-refs-exclude=refs/umbra/*"]
        case .branch(let name): args += [name, "--decorate=short", "--decorate-refs-exclude=refs/umbra/*"]
        }
        args.append("--")
        if let path { args.append(path) }
        args += paths
        if path != nil || !paths.isEmpty { args.insert("--literal-pathspecs", at: 0) }
        let out = try await readOnly(args)
        return GitLogParser.parse(out.text, remotes: await remotes())
    }

    /// Whether `relativePath` is in the last commit, i.e. has a committed version to go back to.
    public func existsInHead(relativePath: String) async -> Bool {
        (try? await readOnly(["cat-file", "-e", "HEAD:" + relativePath])) != nil
    }

    /// The members of `relativePaths` that are files in `HEAD`, from one `ls-tree` per chunk rather
    /// than one process per path. Paths are literal: `*` and `?` in a file name match themselves.
    public func pathsInHead(_ relativePaths: [String]) async -> Set<String> {
        let wanted = Set(relativePaths)
        var found = Set<String>()
        for chunk in Self.chunks(Array(wanted)) {
            let args = ["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] + chunk
            guard let out = try? await readOnly(args) else { continue }
            for name in out.text.split(separator: "\0") where wanted.contains(String(name)) {
                found.insert(String(name))
            }
        }
        return found
    }

    /// Long path lists go to git in pieces so a "revert everything" cannot hit the argument limit.
    /// Each piece is one index update. Do not use this for `commit --only` or `stash push`: those
    /// commands record history, and a second invocation would record a second commit or stash.
    private static let pathsPerInvocation = 200

    /// `--literal-pathspecs` is global and must precede the subcommand. Names such as `star*.txt`
    /// then match that file only.
    private func mutateEachChunk(_ paths: [String], command: [String], mutating: Bool = false) async throws {
        guard !paths.isEmpty else { return }
        for chunk in Self.chunks(paths) {
            let args = ["--literal-pathspecs"] + command + ["--"] + chunk
            if mutating {
                _ = try await mutate(args)
            } else {
                _ = try await runner.run(args, in: root, stdin: nil, environment: nil)
            }
        }
    }

    private static func chunks(_ paths: [String]) -> [[String]] {
        stride(from: 0, to: paths.count, by: pathsPerInvocation).map {
            Array(paths[$0..<min($0 + pathsPerInvocation, paths.count)])
        }
    }

    public func commit(hash: String) async throws -> (commit: GitCommit, body: String)? {
        let args = ["show", "-s", "--format=" + GitLogParser.format + "%B", hash]
        let out = try await readOnly(args)
        let text = out.text
        guard let separator = text.firstIndex(of: "\u{1e}") else { return nil }
        let head = String(text[...separator])
        let body = String(text[text.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let commit = GitLogParser.parse(head, remotes: await remotes()).first else { return nil }
        return (commit, body)
    }

    public func commitChanges(hash: String) async throws -> [GitChangedFile] {
        let out = try await readOnly(["diff-tree", "--root", "-r", "-M", "--name-status", "-z", "--no-commit-id", hash])
        return GitNameStatusParser.parse(out.text)
    }

    /// The files of a commit with their added and removed line counts, in `commitChanges` order.
    public func commitChangesWithStats(hash: String) async throws -> [GitChangedFileStat] {
        async let files = commitChanges(hash: hash)
        async let numstat = readOnly(["diff-tree", "--root", "-r", "-M", "--numstat", "-z", "--no-commit-id", hash])
        let counts = GitNumstatParser.parse(try await numstat.text)
        return try await files.map { file in
            let stat = counts[file.path]
            return GitChangedFileStat(file: file, additions: stat?.additions, deletions: stat?.deletions)
        }
    }

    /// How many commits `scope` reaches.
    public func commitCount(scope: GitLogScope = .all) async throws -> Int {
        var args = ["rev-list", "--count"]
        switch scope {
        case .all: args += ["--exclude=refs/umbra/*", "--all"]
        case .head: args.append("HEAD")
        case .branch(let name): args.append(name)
        }
        args.append("--")
        return Int(try await readOnly(args).text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    public func commitDiff(hash: String, path: String) async throws -> String {
        try await readOnly(["--literal-pathspecs", "show", "--no-ext-diff", "--no-textconv", "--format=", "-M", "--first-parent", hash, "--", path]).text
    }

    public func unstagedDiff(path: String) async throws -> String {
        try await readOnly(["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--", path]).text
    }

    public func stagedDiff(path: String) async throws -> String {
        try await readOnly(["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--cached", "--", path]).text
    }

    /// The file at `path` (relative to the root) as stored in `revision`, or nil when that version
    /// has no such file (added or deleted there, a root commit's parent, an unknown ref).
    public func fileContents(at revision: GitRevision, path: String) async throws -> Data? {
        do {
            return try await readOnly(["cat-file", "blob", revision.objectName(path: path)]).stdout
        } catch GitError.failed {
            return nil
        }
    }

    /// `git show --stat --patch` for the commit detail pane.
    public func show(hash: String) async throws -> String {
        try await readOnly(["show", "--no-color", "--no-ext-diff", "--no-textconv", "--stat", "--patch", hash]).text
    }

    public func authors(limit: Int = 5000) async throws -> [String] {
        let out = try await readOnly(["log", "--exclude=refs/umbra/*", "--all", "-n", "\(limit)", "--format=%an"])
        var seen = Set<String>()
        return out.text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init).filter { seen.insert($0).inserted }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    public func workingTreeDiff(path: String, isUntracked: Bool) async throws -> String {
        guard isUntracked else { return try await readOnly(["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "HEAD", "--", path]).text }
        do {
            return try await readOnly(["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-index", "--", "/dev/null", path]).text
        } catch GitError.failed(let status, _, let stdout) where status == 1 {
            // `--no-index` exits 1 when the files differ, which is the normal case here.
            return String(decoding: stdout, as: UTF8.self)
        }
    }

    /// Blame of `relativePath`, using `contents` (the live buffer) so unsaved edits read as uncommitted.
    public func blame(
        relativePath: String,
        contents: Data,
        options: GitBlameOptions = .default
    ) async throws -> [GitBlameLine] {
        let flags = try Self.blameFlags(options)
        let out = try await readOnly(
            ["--literal-pathspecs", "blame", "--no-textconv", "--porcelain"] + flags + ["--contents", "-", "--", relativePath],
            stdin: contents)
        return GitBlameParser.parse(out.text)
    }

    /// Blame of `relativePath` as it was in `revision` (a hash, or any name `rev-parse` accepts):
    /// IntelliJ's Annotate Revision. Nothing from the working tree is involved.
    public func blame(
        relativePath: String,
        revision: String,
        options: GitBlameOptions = .default
    ) async throws -> [GitBlameLine] {
        guard !revision.isEmpty, !revision.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid revision.") }
        let flags = try Self.blameFlags(options)
        let out = try await readOnly(
            ["--literal-pathspecs", "blame", "--no-textconv", "--porcelain"] + flags + [revision, "--", relativePath])
        return GitBlameParser.parse(out.text)
    }

    private static func blameFlags(_ options: GitBlameOptions) throws -> [String] {
        guard let flags = options.arguments() else { throw GitError.invalidRequest("Enter a valid revision to ignore.") }
        return flags
    }

    public func lastCommitMessage() async -> String? {
        guard let out = try? await readOnly(["log", "-1", "--format=%B"]) else { return nil }
        let text = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Mutations

    public func stage(paths: [String]) async throws {
        try await mutateEachChunk(paths, command: ["add"])
    }

    public func unstage(paths: [String]) async throws {
        // Before the first commit there is no HEAD to restore from: take the entries out of the index
        // instead. `-f` only waives the "index differs from the file" refusal; with `--cached` the
        // working tree is never touched.
        if await !hasCommits() {
            try await mutateEachChunk(paths, command: ["rm", "--cached", "-q", "-f", "-r"])
            return
        }
        try await mutateEachChunk(paths, command: ["restore", "--staged"])
    }

    /// False on an unborn branch (`git init`, no commit yet).
    func hasCommits() async -> Bool {
        (try? await readOnly(["rev-parse", "-q", "--verify", "HEAD"])) != nil
    }

    public func stageAll() async throws {
        _ = try await runner.run(["add", "-A"], in: root, stdin: nil, environment: nil)
    }

    public func unstageAll() async throws {
        if await !hasCommits() {
            do {
                _ = try await runner.run(["rm", "--cached", "-q", "-f", "-r", "--", "."], in: root, stdin: nil, environment: nil)
            } catch GitError.failed(_, let stderr, _) where stderr.contains("did not match any files") {
                // An empty index: nothing was staged.
            }
            return
        }
        _ = try await runner.run(["restore", "--staged", "."], in: root, stdin: nil, environment: nil)
    }

    /// Applies a patch with zero context lines (one hunk from the diff viewer). `toIndex` changes
    /// only the index (stage or, with `reverse`, unstage the hunk); otherwise only the working tree.
    public func applyPatch(_ patch: String, toIndex: Bool, reverse: Bool = false) async throws {
        var args = ["apply", "--unidiff-zero", "--whitespace=nowarn"]
        if toIndex { args.append("--cached") }
        if reverse { args.append("--reverse") }
        args.append("-")
        _ = try await runner.run(args, in: root, stdin: Data(patch.utf8), environment: nil)
    }

    /// The index blob id of `path` (`git rev-parse --verify :path`), or nil when the index has no such file.
    public func indexBlobID(_ path: String) async -> String? {
        await objectID(GitRevision.index.objectName(path: path))
    }

    private func objectID(_ spec: String) async -> String? {
        guard let out = try? await readOnly(["rev-parse", "-q", "--verify", spec]) else { return nil }
        let id = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// Commits only `paths` (plus any `untrackedPaths`, which are added first), whatever else is staged.
    /// - Parameters:
    ///   - signoff: adds a `Signed-off-by` trailer.
    ///   - skipHooks: `--no-verify`: pre-commit and commit-msg hooks do not run.
    ///
    /// Signing prompts (an SSH key's passphrase) go through the repository's network environment,
    /// so a host's credential helper answers them.
    public func commit(
        message: String, paths: [String], untrackedPaths: [String], amend: Bool,
        signoff: Bool = false, skipHooks: Bool = false
    ) async throws -> String {
        if !untrackedPaths.isEmpty {
            try await mutateEachChunk(untrackedPaths, command: ["add"], mutating: true)
        }
        // `--only` commits just `paths` and is an error without any; with none, commit what is staged.
        // One invocation: splitting `--only` across chunks would write several commits.
        var args = ["commit"]
        if !paths.isEmpty { args.insert("--literal-pathspecs", at: 0) }
        if !paths.isEmpty { args.append("--only") }
        if amend { args.append("--amend") }
        if signoff { args.append("--signoff") }
        if skipHooks { args.append("--no-verify") }
        args += ["-m", message]
        if !paths.isEmpty { args += ["--"] + paths }
        let out = try await mutate(args, network: true, extraEnvironment: ["GIT_EDITOR": "true"])
        return out.text
    }

    /// Commits the index as it stands. No pathspec. The panel uses this.
    public func commitIndex(_ commit: GitIndexCommit) async throws -> String {
        let message = commit.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { throw GitError.invalidRequest("The commit message is empty.") }
        return try await self.commit(
            message: message, paths: [], untrackedPaths: [], amend: commit.amend,
            signoff: commit.signoff, skipHooks: commit.skipHooks
        )
    }

    /// `git commit --only` of these literal paths, after adding `untrackedPaths`.
    /// Records the work-tree bytes of `paths`. The agent commit tool uses this.
    public func commitFiles(
        message: String, paths: [String], untrackedPaths: [String], signoff: Bool = false
    ) async throws -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GitError.invalidRequest("The commit message is empty.") }
        guard !paths.isEmpty else { throw GitError.invalidRequest("Name at least one file to commit.") }
        return try await self.commit(
            message: trimmed, paths: paths, untrackedPaths: untrackedPaths, amend: false,
            signoff: signoff, skipHooks: false
        )
    }

    /// Puts `paths` back to their last committed content, in the index and in the working tree,
    /// discarding both staged and unstaged changes. Every path must exist in `HEAD` (see
    /// ``pathsInHead(_:)``): git refuses a file that was never committed, and this changes nothing
    /// when it does. Use ``revert(paths:)`` to skip such files instead.
    public func revertToHead(paths: [String]) async throws {
        for chunk in Self.chunks(paths) {
            _ = try await runner.run(
                ["--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--"] + chunk,
                in: root, stdin: nil, environment: nil
            )
        }
    }

    /// Reverts the paths that have a committed version and reports the rest as skipped (untracked,
    /// or staged as new): there is nothing for them to go back to.
    public func revert(paths: [String]) async throws -> GitRevertResult {
        let inHead = await pathsInHead(paths)
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        let reverted = unique.filter { inHead.contains($0) }
        let skipped = unique.filter { !inHead.contains($0) }
        try await revertToHead(paths: reverted)
        return GitRevertResult(reverted: reverted, skipped: skipped)
    }

    /// Undoes staged renames (and copies): the old name comes back from HEAD, the new one leaves the
    /// index and stays on disk as an untracked file. A copy has no old name to restore (`oldPath` nil).
    public func discardStagedRenames(_ renames: [GitRenameDiscard]) async throws {
        let olds = renames.compactMap(\.oldPath)
        for chunk in Self.chunks(olds) {
            _ = try await mutate(["--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--"] + chunk)
        }
        for chunk in Self.chunks(renames.map(\.newPath)) {
            _ = try await mutate(["--literal-pathspecs", "rm", "--cached", "-q", "-f", "--"] + chunk)
        }
    }

    public func push() async throws -> String {
        let hasUpstream = (try? await runner.run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], in: root, stdin: nil, environment: nil)) != nil
        let args = hasUpstream ? ["push"] : ["push", "-u", "origin", "HEAD"]
        let out = try await runner.run(args, in: root, stdin: nil, environment: await networkEnvironment())
        // git reports push progress on stderr.
        return out.stderr.isEmpty ? out.text : out.stderr
    }

    /// Checks out a local branch. Refuses to discard or overwrite local changes; git's error is returned as-is.
    public func switchBranch(_ name: String) async throws -> String {
        let branch = try validatedBranchName(name)
        let out = try await runner.run(["switch", "--", branch], in: root, stdin: nil, environment: nil)
        return out.stderr.isEmpty ? out.text : out.stderr
    }

    /// Switches and throws away tracked local changes that are in the way (`switch --discard-changes`).
    /// Untracked files stay. The caller must have asked the user.
    public func forceSwitchBranch(_ name: String) async throws -> String {
        let branch = try validatedBranchName(name)
        let out = try await runner.run(["switch", "--discard-changes", "--", branch], in: root, stdin: nil, environment: nil)
        return out.stderr.isEmpty ? out.text : out.stderr
    }

    /// Creates `name` at `HEAD` and switches to it. A name that starts with `-` is rejected before git runs.
    public func createBranch(_ name: String) async throws -> String {
        let branch = try validatedBranchName(name)
        let out = try await runner.run(["switch", "-c", branch], in: root, stdin: nil, environment: nil)
        return out.stderr.isEmpty ? out.text : out.stderr
    }

    /// Fast-forward only. A diverged branch fails and leaves the history unmerged.
    public func pull() async throws -> String {
        try await pull(strategy: .fastForwardOnly)
    }

    func validatedBranchName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { throw GitError.invalidBranchName }
        return trimmed
    }
}
