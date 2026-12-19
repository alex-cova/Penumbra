import Foundation

/// What a worktree's working tree looks like right now.
public struct GitWorktreeState: Sendable, Equatable {
    /// Changed tracked files plus untracked ones.
    public var changedCount: Int
    public var isDirty: Bool { changedCount > 0 }

    public init(changedCount: Int) { self.changedCount = changedCount }
}

/// Whether a worktree can be removed, and what removing it would lose.
public struct GitWorktreeRemovalAssessment: Sendable, Equatable {
    public var blockers: [String]
    public var warnings: [String]
    /// Uncommitted or untracked files: removing needs `force`.
    public var changedCount: Int
    /// Commits only this worktree's branch holds.
    public var unmergedCommits: Int

    public var canRemove: Bool { blockers.isEmpty }
    public var needsForce: Bool { changedCount > 0 }

    public init(blockers: [String], warnings: [String], changedCount: Int, unmergedCommits: Int) {
        self.blockers = blockers
        self.warnings = warnings
        self.changedCount = changedCount
        self.unmergedCommits = unmergedCommits
    }
}

extension GitRepository {
    /// The state of each worktree's working tree, by path, one read-only `status` each. A missing
    /// folder and a bare repository have none.
    public func worktreeStates(_ trees: [GitWorktree]) async -> [String: GitWorktreeState] {
        var states: [String: GitWorktreeState] = [:]
        for tree in trees where !tree.isBare && !tree.isPrunable {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: tree.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  let out = try? await runner.run(
                      ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=normal"],
                      in: URL(fileURLWithPath: tree.path))
            else { continue }
            states[tree.path] = GitWorktreeState(changedCount: GitStatusParser.parse(out.text).count)
        }
        return states
    }

    public func worktreeLock(path: String, reason: String? = nil) async throws {
        guard !path.isEmpty, !path.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid worktree path.") }
        var args = ["worktree", "lock"]
        if let reason, !reason.isEmpty { args += ["--reason", reason] }
        args += ["--", path]
        _ = try await mutate(args)
    }

    public func worktreeUnlock(path: String) async throws {
        guard !path.isEmpty, !path.hasPrefix("-") else { throw GitError.invalidRequest("Enter a valid worktree path.") }
        _ = try await mutate(["worktree", "unlock", "--", path])
    }

    /// Forgets worktrees whose folders are gone.
    public func worktreePrune() async throws {
        _ = try await mutate(["worktree", "prune"])
    }

    /// What removing the worktree at `path` would do. The main worktree and a locked one cannot be
    /// removed; uncommitted files and commits no other branch holds are warned about.
    public func assessWorktreeRemoval(path: String) async -> GitWorktreeRemovalAssessment {
        let trees = (try? await worktreeList()) ?? []
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let index = trees.firstIndex(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == standard }) else {
            return GitWorktreeRemovalAssessment(blockers: ["This is not a worktree of the repository."], warnings: [], changedCount: 0, unmergedCommits: 0)
        }
        let tree = trees[index]
        var blockers: [String] = []
        var warnings: [String] = []
        if index == 0 { blockers.append("This is the repository's main working tree: it cannot be removed.") }
        if tree.isLocked {
            blockers.append("It is locked" + (tree.lockReason.map { " (\($0))" } ?? "") + ". Unlock it first.")
        }
        let changed = await worktreeStates([tree])[tree.path]?.changedCount ?? 0
        if changed > 0 {
            warnings.append("\(changed) uncommitted \(changed == 1 ? "file" : "files") would be lost.")
        }
        var unmerged = 0
        if let branch = tree.branch {
            // `--exclude` is matched against the name under `--branches`, without the `refs/heads/` prefix.
            let args = ["rev-list", "--count", "refs/heads/\(branch)", "--not", "--exclude=\(branch)", "--branches", "--remotes"]
            if let out = try? await readOnly(args), let count = Int(out.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                unmerged = count
            }
            if unmerged > 0 {
                warnings.append("\(branch) has \(unmerged) \(unmerged == 1 ? "commit" : "commits") that no other branch holds. The branch stays; removing the worktree does not delete it.")
            }
        }
        return GitWorktreeRemovalAssessment(blockers: blockers, warnings: warnings, changedCount: changed, unmergedCommits: unmerged)
    }
}
