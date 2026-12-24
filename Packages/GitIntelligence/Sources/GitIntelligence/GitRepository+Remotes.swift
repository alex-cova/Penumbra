import Foundation

/// Fetch, pull and push: the commands that talk to another repository. They run with the
/// repository's `network` environment and report progress while they work.
extension GitRepository {
    /// What git printed: progress and notices go to stderr, so that wins when there is any.
    func report(_ output: GitOutput) -> String {
        output.stderr.isEmpty ? output.text : output.stderr
    }

    /// Runs a command that changes the repository, with network credentials when `network` is set.
    func mutate(
        _ args: [String], network usesNetwork: Bool = false, extraEnvironment: [String: String] = [:],
        stdin: Data? = nil, onProgress: GitProgressHandler? = nil, timeout: Duration? = nil
    ) async throws -> GitOutput {
        var environment = usesNetwork ? await networkEnvironment() : [:]
        environment.merge(extraEnvironment) { _, new in new }
        return try await runner.run(
            args, in: root, stdin: stdin, environment: environment.isEmpty ? nil : environment,
            onProgress: onProgress ?? progress, timeout: timeout
        )
    }

    public func remoteDetails() async -> [GitRemote] {
        (try? await remoteDetailsResult()) ?? []
    }

    /// Like ``remoteDetails()``, for callers that must tell "no remotes" from "git failed".
    public func remoteDetailsResult() async throws -> [GitRemote] {
        GitRemoteParser.parse(try await readOnly(["remote", "-v"]).text)
    }

    /// Every address `git push <name>` would send to: each `pushurl` (or the `url`), after
    /// `url.*.insteadOf` and `pushInsteadOf` rewriting.
    public func pushURLs(remote name: String) async throws -> [String] {
        guard !name.isEmpty, !name.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid remote name.") }
        let out = try await readOnly(["remote", "get-url", "--push", "--all", name])
        return out.text.split(separator: "\n").map(String.init)
    }

    /// Makes `branch` track the branch of the same name on `remote`, which must have been fetched
    /// or pushed.
    public func setUpstream(branch: String, remote: String) async throws {
        let branch = try validatedBranchName(branch)
        guard !remote.isEmpty, !remote.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid remote name.") }
        _ = try await mutate(["branch", "--set-upstream-to=\(remote)/\(branch)", branch])
    }

    /// `git remote add`. Fails when the name is taken; an existing remote is never rewritten.
    public func addRemote(name: String, url: String) async throws {
        guard !name.isEmpty, !url.isEmpty, !name.hasPrefix("-"), !url.hasPrefix("-") else {
            throw GitError.invalidRequest("A remote needs a name and an address that do not start with a dash.")
        }
        _ = try await mutate(["remote", "add", "--", name, url])
    }

    /// `fetch` of one remote, or of all of them when `remote` is nil. `prune` drops remote-tracking
    /// branches that no longer exist on the remote.
    @discardableResult
    public func fetch(
        remote: String? = nil, prune: Bool = true, onProgress: GitProgressHandler? = nil, timeout: Duration? = nil
    ) async throws -> String {
        var args = ["fetch", "--progress"]
        if prune { args.append("--prune") }
        if let remote {
            guard !remote.isEmpty, !remote.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid remote name.") }
            args.append(remote)
        } else {
            args.append("--all")
        }
        return report(try await mutate(args, network: true, onProgress: onProgress, timeout: timeout))
    }

    /// Updates the current branch from its upstream. `autostash` saves and restores uncommitted
    /// changes around a merge or rebase; a fast-forward needs neither.
    ///
    /// Cancelling the calling task stops the download. Once that is done the merge or rebase runs to its
    /// end: git stopped half way leaves the branch in the middle of a merge, with the autostashed changes
    /// in neither the working tree nor the stash list.
    @discardableResult
    public func pull(strategy: GitPullStrategy, autostash: Bool = false, onProgress: GitProgressHandler? = nil) async throws -> String {
        // With no upstream or no commit yet there is nothing to integrate in a second step; git's own
        // command handles both, and says what is missing.
        guard (try? await readOnly(["rev-parse", "-q", "--verify", "@{u}"])) != nil, await hasCommits() else {
            return try await pullInOneStep(strategy: strategy, autostash: autostash, onProgress: onProgress)
        }
        _ = try await mutate(["fetch", "--progress"], network: true, onProgress: onProgress)
        try Task.checkCancellation()

        var args: [String]
        switch strategy {
        case .fastForwardOnly:
            args = ["merge", "--ff-only"]
        case .merge:
            args = ["merge", "--no-edit"]
            // `git pull` reads this setting and `git merge` does not.
            switch await config("pull.ff") {
            case "only":
                args.append("--ff-only")
            case "false":
                args.append("--no-ff")
            default:
                break
            }
        case .rebase:
            args = ["rebase"]
        }
        if autostash { args.append("--autostash") }
        // What the fetch marked for merging, which is what `git pull` merges; a rebase without an argument
        // takes the upstream and its fork point, as `git pull --rebase` does.
        if strategy != .rebase { args.append("FETCH_HEAD") }
        let integration = args
        return try await uncancellable {
            report(try await mutate(integration, network: true, extraEnvironment: ["GIT_EDITOR": "true"], onProgress: onProgress))
        }
    }

    /// Runs `body` to its end even when the calling task is cancelled: for the steps git must not be
    /// stopped in the middle of.
    func uncancellable<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task { try await body() }.value
    }

    private func pullInOneStep(
        strategy: GitPullStrategy, autostash: Bool, onProgress: GitProgressHandler?
    ) async throws -> String {
        var args = ["pull", "--progress"]
        switch strategy {
        case .fastForwardOnly: args.append("--ff-only")
        case .merge: args += ["--no-rebase", "--no-edit"]
        case .rebase: args.append("--rebase")
        }
        if autostash { args.append("--autostash") }
        // No editor can open for a merge message or a rebase todo: nothing would answer it.
        return report(try await mutate(args, network: true, extraEnvironment: ["GIT_EDITOR": "true"], onProgress: onProgress))
    }

    @discardableResult
    public func push(_ options: GitPushOptions, onProgress: GitProgressHandler? = nil) async throws -> String {
        var args = ["push", "--progress"]
        if options.setUpstream { args.append("--set-upstream") }
        if options.forceWithLease { args.append("--force-with-lease") }
        switch options.tags {
        case .none: break
        case .following: args.append("--follow-tags")
        case .all: args.append("--tags")
        }
        let needsRemote = options.setUpstream || options.targetBranch != nil || options.source != "HEAD"
        if let remote = options.remote ?? (needsRemote ? "origin" : nil) {
            guard !remote.isEmpty, !remote.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid remote name.") }
            args.append(remote)
            guard !options.source.isEmpty, !options.source.hasPrefix("-") else {
                throw GitError.invalidRequest("Choose what to push.")
            }
            if let target = options.targetBranch {
                let branch = try validatedBranchName(target)
                args.append("\(options.source):refs/heads/\(branch)")
            } else {
                args.append(options.source)
            }
        }
        return report(try await mutate(args, network: true, onProgress: onProgress))
    }

    /// The commits `range` selects (`a..b`), newest first.
    public func commits(in range: String, limit: Int = 500) async throws -> [GitCommit] {
        guard !range.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid revision range.") }
        let args = ["log", "--date-order", "--format=" + GitLogParser.format, "-n", "\(limit)", range, "--"]
        let out = try await readOnly(args)
        return GitLogParser.parse(out.text, remotes: await remotes())
    }
}
