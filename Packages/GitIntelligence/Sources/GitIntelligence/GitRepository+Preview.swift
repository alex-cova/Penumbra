import Foundation

/// Previews of the operations the graph offers, and the one write they need that has no command of
/// its own: moving a branch with a compare-and-set.
extension GitRepository {
    /// The commit `revision` names, or nil.
    public func resolveCommit(_ revision: String) async -> String? {
        guard !revision.isEmpty, !revision.hasPrefix("-"),
              let out = try? await readOnly(["rev-parse", "-q", "--verify", revision + "^{commit}"]) else { return nil }
        let id = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private func isAncestor(_ ancestor: String, of descendant: String) async -> Bool {
        (try? await readOnly(["merge-base", "--is-ancestor", ancestor, descendant])) != nil
    }

    private func mergeBase(_ first: String, _ second: String) async -> String? {
        guard let out = try? await readOnly(["merge-base", first, second]) else { return nil }
        let id = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private func count(_ range: String) async -> Int {
        guard let out = try? await readOnly(["rev-list", "--count", range, "--"]) else { return 0 }
        return Int(out.text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private func commitsIn(_ range: String) async -> [GitCommit] {
        (try? await commits(in: range, limit: GitOperationPreview.commitLimit)) ?? []
    }

    /// The files `git merge-tree` says would conflict merging `other` into `base`; empty when it
    /// merges cleanly, nil when git cannot predict (before 2.38 there is no `--write-tree`).
    func predictedConflicts(base: String, other: String, mergeBase: String? = nil) async -> [String]? {
        var args = ["merge-tree", "--write-tree", "--name-only", "--no-messages"]
        if let mergeBase { args.append("--merge-base=\(mergeBase)") }
        args += [base, other]
        do {
            _ = try await readOnly(args)
            return []
        } catch GitError.failed(let status, _, let stdout) where status == 1 {
            // "<tree id>\n<file>\n<file>\n": the conflicted names follow the tree id.
            let lines = String(decoding: stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            return lines.dropFirst().prefix { !$0.isEmpty }.map(String.init)
        } catch {
            return nil
        }
    }

    /// Merging `source` into `destination` (a branch or any revision).
    public func previewMerge(source: String, into destination: String) async throws -> GitOperationPreview {
        guard let sourceHash = await resolveCommit(source), let destinationHash = await resolveCommit(destination) else {
            throw GitError.invalidRequest("One of these revisions no longer exists.")
        }
        var preview = GitOperationPreview(kind: .merge, sourceName: source, destinationName: destination,
                                          sourceHash: sourceHash, destinationHash: destinationHash)
        let base = await mergeBase(destinationHash, sourceHash)
        preview.isUpToDate = base == sourceHash
        preview.isFastForward = !preview.isUpToDate && base == destinationHash
        let range = "\(destinationHash)..\(sourceHash)"
        preview.commits = await commitsIn(range)
        preview.commitCount = await count(range)
        if !preview.isUpToDate, !preview.isFastForward {
            preview.conflictedFiles = await predictedConflicts(base: destinationHash, other: sourceHash)
        } else {
            preview.conflictedFiles = []
        }
        return preview
    }

    /// Rebasing `branch` onto `onto`: the commits of `branch` that `onto` does not have are replayed.
    public func previewRebase(_ branch: String, onto: String) async throws -> GitOperationPreview {
        guard let branchHash = await resolveCommit(branch), let ontoHash = await resolveCommit(onto) else {
            throw GitError.invalidRequest("One of these revisions no longer exists.")
        }
        var preview = GitOperationPreview(kind: .rebase, sourceName: branch, destinationName: onto,
                                          sourceHash: branchHash, destinationHash: ontoHash)
        let base = await mergeBase(ontoHash, branchHash)
        preview.isUpToDate = base == ontoHash
        let range = "\(ontoHash)..\(branchHash)"
        preview.commits = await commitsIn(range)
        preview.commitCount = await count(range)
        preview.conflictsAreApproximate = true
        if preview.isUpToDate {
            preview.conflictedFiles = []
            preview.notes.append("\(branch) is already based on \(onto).")
        } else {
            preview.conflictedFiles = await predictedConflicts(base: ontoHash, other: branchHash)
            if let oldest = preview.commits.last {
                preview.publishedOn = await remoteBranchesContaining(oldest.hash)
            }
        }
        return preview
    }

    /// Cherry-picking `commit` onto `destination`.
    public func previewCherryPick(_ commit: String, onto destination: String) async throws -> GitOperationPreview {
        guard let commitHash = await resolveCommit(commit), let destinationHash = await resolveCommit(destination) else {
            throw GitError.invalidRequest("One of these revisions no longer exists.")
        }
        var preview = GitOperationPreview(kind: .cherryPick, sourceName: commit, destinationName: destination,
                                          sourceHash: commitHash, destinationHash: destinationHash)
        preview.commits = await commitsIn("\(commitHash)^!")
        preview.commitCount = preview.commits.count
        if preview.commits.first?.isMerge == true {
            throw GitError.invalidRequest("A merge commit cannot be cherry-picked here: it has more than one parent.")
        }
        if await isAncestor(commitHash, of: destinationHash) {
            preview.isUpToDate = true
            preview.notes.append("\(destination) already contains this commit.")
            preview.conflictedFiles = []
            return preview
        }
        if let parent = preview.commits.first?.parents.first {
            preview.conflictedFiles = await predictedConflicts(base: destinationHash, other: commitHash, mergeBase: parent)
        }
        return preview
    }

    /// Moving the local branch `name` to `target`: a fast-forward adds commits, anything else leaves some behind.
    public func previewMoveBranch(_ name: String, to target: String) async throws -> GitOperationPreview {
        guard let old = await resolveCommit("refs/heads/\(name)"), let new = await resolveCommit(target) else {
            throw GitError.invalidRequest("This branch or commit no longer exists.")
        }
        var preview = GitOperationPreview(kind: .moveBranch, sourceName: name, destinationName: target,
                                          sourceHash: old, destinationHash: new)
        preview.isUpToDate = old == new
        guard !preview.isUpToDate else { return preview }
        preview.isFastForward = await isAncestor(old, of: new)
        preview.commits = await commitsIn("\(old)..\(new)")
        preview.commitCount = await count("\(old)..\(new)")
        preview.droppedCommits = await commitsIn("\(new)..\(old)")
        preview.droppedCount = await count("\(new)..\(old)")
        if let oldest = preview.droppedCommits.last {
            preview.publishedOn = await remoteBranchesContaining(oldest.hash)
        }
        if await currentBranch() == name {
            preview.notes.append("\(name) is checked out: moving it would change your working tree, so use Reset instead.")
        } else if let trees = try? await worktreeList(), trees.contains(where: { $0.branch == name }) {
            preview.notes.append("\(name) is checked out in another worktree.")
        }
        return preview
    }

    /// Throws unless both names still mean what they did when `preview` was made. Run it immediately
    /// before the operation, inside the same action, so what the user confirmed is what runs.
    public func revalidate(_ preview: GitOperationPreview) async throws {
        let source = preview.kind == .moveBranch ? "refs/heads/\(preview.sourceName)" : preview.sourceName
        let sourceNow = await resolveCommit(source)
        let destinationNow = await resolveCommit(preview.destinationName)
        guard sourceNow == preview.sourceHash else {
            throw GitError.invalidRequest("\(preview.sourceName) moved since the preview. Look at it again.")
        }
        guard destinationNow == preview.destinationHash else {
            throw GitError.invalidRequest("\(preview.destinationName) moved since the preview. Look at it again.")
        }
    }

    /// Points the local branch `name` at `hash` when it still points at `expected`: git itself
    /// refuses the update when the branch has moved in between. A branch that is checked out here or
    /// in another worktree is refused, since moving it would leave that working tree behind.
    public func moveBranch(_ name: String, to hash: String, expecting expected: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"),
              (4...64).contains(hash.count), hash.allSatisfy(\.isHexDigit),
              (4...64).contains(expected.count), expected.allSatisfy(\.isHexDigit) else {
            throw GitError.invalidRequest("Enter a valid branch and commit.")
        }
        if await currentBranch() == name {
            throw GitError.invalidRequest("\(name) is checked out. Use Reset to move the current branch.")
        }
        if let trees = try? await worktreeList(), trees.contains(where: { $0.branch == name }) {
            throw GitError.invalidRequest("\(name) is checked out in another worktree.")
        }
        do {
            _ = try await mutate(["update-ref", "-m", "umbra: move \(name) to \(hash.prefix(7))",
                                  "refs/heads/\(name)", hash, expected])
        } catch GitError.failed {
            throw GitError.invalidRequest("\(name) moved since the preview. Look at it again.")
        }
    }
}
