import Foundation
import GitIntelligence

/// Review uses the worker checkout as the source, never the transcript's inferred changes.
struct IDEAgentWorkerReview: Sendable {
    enum Scope: String, CaseIterable {
        case combined = "Combined"
        case committed = "Base to HEAD"
        case pending = "Uncommitted"
    }

    struct Snapshot: Equatable {
        let scope: Scope
        let head: String
        let files: [GitChangedFile]
    }

    struct Preview: Equatable {
        let snapshot: Snapshot
        let file: GitChangedFile
        let patch: Data
        let conflict: String?
        let discardBlock: String?

        /// Keep full blob IDs in the patch used for validation, out of the code preview.
        var displayDiff: String {
            (String(bytes: patch, encoding: .utf8) ?? "")
                .components(separatedBy: "\n")
                .filter { !$0.hasPrefix("index ") }
                .joined(separator: "\n")
        }
    }

    let project: URL
    let checkout: URL
    let branch: String
    let base: String
    let store: IDEAgentWorktreeStore
    let runner: any GitRunning

    private func validate() async throws -> (repository: GitRepository, head: String) {
        guard [40, 64].contains(base.count), base.allSatisfy(\.isHexDigit),
              store.records().contains(where: { $0.path == checkout.path && $0.branch == branch }),
              let repo = await GitRepository.discover(from: project, runner: runner),
              repo.root.resolvingSymlinksInPath().path != checkout.resolvingSymlinksInPath().path,
              let tree = try await repo.worktreeList().first(where: { worktree in
                  worktree.branch == branch
                      && URL(fileURLWithPath: worktree.path).resolvingSymlinksInPath().path
                      == checkout.resolvingSymlinksInPath().path
              })
        else { throw GitError.invalidRequest("The assigned worker checkout or branch is no longer available.") }
        return (repo, tree.head)
    }

    // A temporary index makes untracked files visible to rename detection and patch generation.
    // Never change either real index, including when the worker has staged edits.
    private func diff(_ scope: Scope, head: String, paths: [String]? = nil) async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var environment = ["GIT_OPTIONAL_LOCKS": "0"]
        defer { if scope != .committed { try? FileManager.default.removeItem(at: folder) } }
        if scope != .committed {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            environment["GIT_INDEX_FILE"] = folder.appendingPathComponent("index").path
            _ = try await runner.run(["read-tree", head], in: checkout, stdin: nil, environment: environment)
            _ = try await runner.run(["add", "--intent-to-add", "--all", "--", "."],
                                     in: checkout, stdin: nil, environment: environment)
        }
        var args = ["--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
                    "--src-prefix=a/", "--dst-prefix=b/", "--find-renames"]
        if paths == nil { args += ["--name-status", "-z"] } else { args += ["--full-index", "--patch"] }
        args.append(scope == .pending ? head : base)
        if scope == .committed { args.append(head) }
        args += ["--"] + (paths ?? [])
        return try await runner.run(args, in: checkout, stdin: nil, environment: environment).stdout
    }

    func load(_ scope: Scope) async throws -> Snapshot {
        let (_, head) = try await validate()
        let data = try await diff(scope, head: head)
        guard let list = String(data: data, encoding: .utf8) else {
            throw GitError.invalidRequest("The worker contains filenames that cannot be displayed.")
        }
        return Snapshot(scope: scope, head: head, files: GitNameStatusParser.parse(list))
    }

    private func paths(_ file: GitChangedFile) -> [String] {
        [file.oldPath, file.path].compactMap { $0 }
    }

    private func checkBuffers(_ paths: [String], root: URL, unsaved: Set<String>) throws {
        for path in paths {
            let url = root.appendingPathComponent(path).resolvingSymlinksInPath()
            if unsaved.contains(url.path) {
                throw GitError.invalidRequest("Save or close the unsaved buffer for \(path) first.")
            }
        }
    }

    private func checkDestination(_ paths: [String], root: URL, unsaved: Set<String>) async throws {
        try checkBuffers(paths, root: root, unsaved: unsaved)
        let status = try await runner.run([
            "--literal-pathspecs",
            "status",
            "--porcelain",
            "-z",
            "--untracked-files=all",
            "--ignored",
            "--"
        ] + paths, in: root)
        let committed = try await runner.run([
            "--literal-pathspecs",
            "diff",
            "--name-only",
            "-z",
            "--no-ext-diff",
            "--no-textconv",
            base,
            "HEAD",
            "--"
        ] + paths, in: root)
        guard status.stdout.isEmpty, committed.stdout.isEmpty else {
            throw GitError.invalidRequest("Project files differ from the worker base. Resolve local or overlapping changes first.")
        }
    }

    func preview(_ file: GitChangedFile, in snapshot: Snapshot, unsaved: Set<String>) async throws -> Preview {
        let (repo, head) = try await validate()
        guard snapshot.head == head, snapshot.files.contains(file) else { throw Self.stale }
        let names = paths(file)
        let patch = try await diff(snapshot.scope, head: head, paths: names)
        guard !patch.isEmpty else { throw Self.stale }
        guard patch.count <= 1_000_000, let text = String(data: patch, encoding: .utf8),
              !text.contains("\nBinary files "), !text.contains("\nGIT binary patch"),
              !text.contains(" 160000\n"), !text.contains(" 120000\n")
        else { throw GitError.invalidRequest("Review large, binary, symlink or submodule changes in Git.") }
        var conflict: String?
        var discardBlock: String?
        if snapshot.scope != .committed {
            try checkBuffers(names, root: checkout, unsaved: unsaved)
            let staged = try await runner.run([
                "--literal-pathspecs",
                "diff",
                "--cached",
                "--name-only",
                "--no-ext-diff",
                "--no-textconv",
                "-z",
                "--"
            ] + names, in: checkout)
            if !staged.stdout.isEmpty { discardBlock = "Unstage this change in the worker before discarding it." }
        }
        if snapshot.scope == .combined {
            do { try await checkDestination(names, root: repo.root, unsaved: unsaved) } catch { conflict = error.localizedDescription }
        }
        return Preview(snapshot: snapshot, file: file, patch: patch, conflict: conflict, discardBlock: discardBlock)
    }

    private static let stale = GitError.invalidRequest("The review changed. Refresh and inspect the file again.")

    /// Combined patches go to the project. Only an unstaged worker patch can be reversed.
    func perform(_ reviewed: Preview, buffers: @MainActor () throws -> Set<String>) async throws {
        let scope = reviewed.snapshot.scope
        guard scope != .committed else { throw Self.stale }
        let reverse = scope == .pending
        let (repo, _) = try await validate()
        let target = reverse ? checkout : repo.root
        let names = paths(reviewed.file)
        let current = try await load(scope)
        guard current == reviewed.snapshot else { throw Self.stale }
        let fresh = try await preview(reviewed.file, in: current, unsaved: try await buffers())
        guard fresh.patch == reviewed.patch else { throw Self.stale }
        if let reason = reverse ? fresh.discardBlock : fresh.conflict { throw GitError.invalidRequest(reason) }
        let args = ["apply", "--whitespace=nowarn"] + (reverse ? ["--reverse"] : [])
        _ = try await runner.run(args + ["--check", "-"], in: target, stdin: fresh.patch, environment: nil)
        if !reverse { try await checkDestination(names, root: target, unsaved: try await buffers()) }
        let latest = try await buffers()
        try checkBuffers(names, root: target, unsaved: latest)
        try checkBuffers(names, root: checkout, unsaved: latest)
        _ = try await runner.run(args + ["-"], in: target, stdin: fresh.patch, environment: nil)
    }

    func cleanup(buffers: @MainActor () throws -> Set<String>) async throws -> String {
        let (repo, head) = try await validate()
        let status = try await runner.run(["status", "--porcelain", "-z", "--ignored", "--untracked-files=all"], in: checkout)
        guard status.stdout.isEmpty else {
            throw GitError.invalidRequest("The worker still has edits, untracked or ignored files. Keep the checkout until it is clean.")
        }
        let merged = try await runner.run(["merge-base", head, "HEAD"], in: repo.root)
        guard merged.text.trimmingCharacters(in: .whitespacesAndNewlines) == head else {
            throw GitError.invalidRequest("Merge the worker branch before removing its checkout.")
        }
        guard try await validate().head == head,
              try await !buffers().contains(where: { $0.hasPrefix(checkout.resolvingSymlinksInPath().path + "/") })
        else { throw Self.stale }
        return try await store.discard(repository: repo, path: checkout.path)
    }
}
