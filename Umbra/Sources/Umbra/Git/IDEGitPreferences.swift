import Darwin
import Foundation
import GitIntelligence

/// Version control settings that live in `UserDefaults` and are read where they are used.
enum IDEGitPreferences {
    static let updateStrategyKey = "umbra.git.updateStrategy"
    static let asksBeforeUpdateKey = "umbra.git.asksBeforeUpdate"
    static let protectedBranchesKey = "umbra.git.protectedBranches"
    static let fetchIntervalKey = "umbra.git.fetchIntervalMinutes"
    static let workspaceEnabledKey = "umbra.git.workspace.enabled"
    static let recoveryRetentionKey = "umbra.git.recoveryRetentionDays"
    static let keepsRecoveryReferencesKey = "umbra.git.keepRecoveryReferences"
    static let writesCommitGraphKey = "umbra.git.writeCommitGraph"

    static let defaultProtectedBranches = "main, master"

    /// What Update Project does when it does not ask: rebase or merge.
    static var updateStrategy: GitPullStrategy {
        get { UserDefaults.standard.string(forKey: updateStrategyKey) == "rebase" ? .rebase : .merge }
        set { UserDefaults.standard.set(newValue == .rebase ? "rebase" : "merge", forKey: updateStrategyKey) }
    }

    static var asksBeforeUpdate: Bool {
        get { UserDefaults.standard.object(forKey: asksBeforeUpdateKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: asksBeforeUpdateKey) }
    }

    /// Glob patterns (`main`, `release/*`) of branches that refuse a force push and ask before a delete.
    static var protectedBranchPatterns: [String] {
        get { patterns(from: UserDefaults.standard.string(forKey: protectedBranchesKey) ?? defaultProtectedBranches) }
        set { UserDefaults.standard.set(newValue.joined(separator: ", "), forKey: protectedBranchesKey) }
    }

    /// Whether Umbra may write git's commit-graph cache (`.git/objects/info/commit-graph`) into a large
    /// repository that has none. On by default: it is a cache git writes itself during `gc`, not a
    /// reference, and no push sends it; it makes a History page several times faster.
    static var writesCommitGraph: Bool {
        get { UserDefaults.standard.object(forKey: writesCommitGraphKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: writesCommitGraphKey) }
    }

    /// Repositories with fewer commits than this are fast without a commit-graph.
    static let commitGraphMinimumCommits = 20_000

    /// Whether an operation also writes `refs/umbra/recovery/*` to keep the commits it left behind from
    /// being collected. Off by default: they are real references in the repository, which other Git tools
    /// list and `git push --mirror` sends. The undo history itself works either way.
    static var keepsRecoveryReferences: Bool {
        get { UserDefaults.standard.bool(forKey: keepsRecoveryReferencesKey) }
        set { UserDefaults.standard.set(newValue, forKey: keepsRecoveryReferencesKey) }
    }

    /// Days the commits an operation left behind are kept reachable (`refs/umbra/recovery/…`) so it can
    /// be undone; 30 by default.
    static var recoveryRetentionDays: Int {
        get {
            let stored = UserDefaults.standard.object(forKey: recoveryRetentionKey) as? Int ?? 30
            return min(365, max(1, stored))
        }
        set { UserDefaults.standard.set(min(365, max(1, newValue)), forKey: recoveryRetentionKey) }
    }

    /// Minutes between background fetches; 0 (the default) never fetches by itself.
    static var fetchIntervalMinutes: Int {
        get { max(0, UserDefaults.standard.integer(forKey: fetchIntervalKey)) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: fetchIntervalKey) }
    }

    /// Whether the Git workspace (the graph window mode) is offered. Off by default while it is built
    /// milestone by milestone; `UMBRA_GIT_WORKSPACE=1` forces it on for a launch.
    static var workspaceEnabled: Bool {
        get {
            if ProcessInfo.processInfo.environment["UMBRA_GIT_WORKSPACE"] == "1" { return true }
            return UserDefaults.standard.bool(forKey: workspaceEnabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: workspaceEnabledKey) }
    }

    static func patterns(from text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func isProtected(_ branch: String, patterns: [String]? = nil) -> Bool {
        (patterns ?? protectedBranchPatterns).contains { fnmatch($0, branch, 0) == 0 }
    }

    /// The default for the Update Project sheet: `pull.rebase` of the repository when it is set,
    /// else the last choice the user made.
    static func initialUpdateStrategy(repositoryPullRebase: String?) -> GitPullStrategy {
        switch repositoryPullRebase?.lowercased() {
        case "true", "merges", "interactive": return .rebase
        case "false": return .merge
        default: return updateStrategy
        }
    }
}
