import Foundation

/// What `ensureCommitGraph` did, and why when it did nothing.
public enum GitCommitGraphOutcome: Sendable, Equatable {
    case written(commits: Int)
    case alreadyPresent
    /// Fewer commits than the host's threshold: a page is fast without one.
    case tooSmall(commits: Int)
    /// `core.commitGraph=false`: the user turned git's own use of it off.
    case disabledByConfig
    /// A shallow clone: git does not read a commit-graph there.
    case shallow
    /// A merge, rebase or other operation is waiting for the user.
    case operationInProgress
}

extension GitRepository {
    /// Whether the repository already has a commit-graph file (single or split chain).
    public func hasCommitGraph() async -> Bool {
        for name in ["objects/info/commit-graph", "objects/info/commit-graphs/commit-graph-chain"] {
            guard let out = try? await readOnly(["rev-parse", "--git-path", name]) else { continue }
            let path = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { continue }
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) { return true }
        }
        return false
    }

    /// Writes `git commit-graph write --reachable` when the repository is large enough to gain from it
    /// and has none. A cache under `.git/objects/info/`: no reference, nothing a push sends, deletable.
    /// Git itself writes it during `gc`; this is for a repository that has not had one. Counting the
    /// commits is one `rev-list --count`, so a caller runs this off the main actor and once per open.
    public func ensureCommitGraph(minimumCommits: Int = 20_000) async -> GitCommitGraphOutcome {
        if state().operation != nil { return .operationInProgress }
        if let out = try? await readOnly(["config", "--type=bool", "--get", "core.commitGraph"]),
           out.text.trimmingCharacters(in: .whitespacesAndNewlines) == "false" {
            return .disabledByConfig
        }
        if let out = try? await readOnly(["rev-parse", "--is-shallow-repository"]),
           out.text.trimmingCharacters(in: .whitespacesAndNewlines) == "true" {
            return .shallow
        }
        if await hasCommitGraph() { return .alreadyPresent }
        let count = (try? await commitCount(scope: .all)) ?? 0
        guard count >= minimumCommits else { return .tooSmall(commits: count) }
        do {
            _ = try await mutate(["commit-graph", "write", "--reachable"], timeout: .seconds(300))
            return .written(commits: count)
        } catch {
            return .tooSmall(commits: count)
        }
    }
}
