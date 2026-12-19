import Foundation
import GitIntelligence

/// Where a new worktree goes and whether a request for one makes sense. Pure.
enum IDEGitWorktreeNaming {
    /// `<repo>-<branch>` beside the repository (`/` in a branch name becomes `-`).
    static func defaultFolder(repositoryRoot: URL, branch: String) -> URL {
        let name = branch.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        let leaf = name.isEmpty ? repositoryRoot.lastPathComponent + "-worktree" : repositoryRoot.lastPathComponent + "-" + name
        return repositoryRoot.deletingLastPathComponent().appendingPathComponent(leaf, isDirectory: true)
    }

    /// Why the request cannot be made, or nil.
    static func problem(branch: String, folder: URL, repositoryRoot: URL, fileManager: FileManager = .default) -> String? {
        let name = branch.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "Enter a branch name." }
        if name.hasPrefix("-") { return "A branch name cannot start with a dash." }
        let target = folder.standardizedFileURL.path
        let root = repositoryRoot.standardizedFileURL.path
        if target == root || target.hasPrefix(root + "/") { return "Choose a folder outside this repository." }
        if fileManager.fileExists(atPath: target) { return "That folder already exists. Choose a new one." }
        if !fileManager.fileExists(atPath: folder.deletingLastPathComponent().path) {
            return "The folder's parent does not exist."
        }
        return nil
    }

    /// Whether `path` is one an agent chat created and still owns.
    static func isAgentOwned(path: String, records: [IDEAgentWorktreeRecord]) -> Bool {
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        return records.contains { URL(fileURLWithPath: $0.path).standardizedFileURL.path == standard }
    }
}

/// A request for a new worktree, with what the sheet starts from.
struct IDEGitNewWorktreeRequest: Identifiable {
    let id = UUID()
    let repositoryRoot: URL
    let startPoint: String
}

/// Creating, opening and safely removing worktrees.
extension IDEGitStatusModel {
    func requestNewWorktree() {
        guard let rootURL else { return }
        sheets.present(.newWorktree(IDEGitNewWorktreeRequest(repositoryRoot: rootURL, startPoint: currentBranch ?? "HEAD")))
    }

    /// Adds a worktree on a new branch and, when asked, opens it in its own window.
    func addWorktree(branch: String, startPoint: String, folder: URL, open: Bool) {
        let name = branch.trimmingCharacters(in: .whitespaces)
        let start = startPoint.trimmingCharacters(in: .whitespaces)
        runGitAction({ repo in
            _ = try await repo.worktreeAdd(path: folder.path, branch: name, startPoint: start.isEmpty ? nil : start)
            return "Created worktree \(name) at \(folder.lastPathComponent)"
        }, activity: "Creating worktree…", onSuccess: { [weak self] in
            self?.onWorktreesChanged?()
            if open { IDEGitRepositoryOpening.open(folder) }
        })
    }

    /// Looks at what removing would lose, refuses what must not go, and confirms the rest.
    func requestRemoveWorktree(_ tree: GitWorktree, isCurrentWindow: Bool, isAgentOwned: Bool) {
        if isCurrentWindow { return fail("This window is on that worktree. Open another one first.") }
        if isAgentOwned {
            return fail("An agent chat owns this worktree. Discard it from the agent panel so its chat is not left without one.")
        }
        guard let rootURL else { return }
        Task { [weak self] in
            guard let self, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            let assessment = await repo.assessWorktreeRemoval(path: tree.path)
            if let blocker = assessment.blockers.first { return self.fail(blocker) }
            let lines = assessment.warnings + ["The folder is deleted. The branch stays."]
            self.sheets.present(.confirm(IDEGitConfirmation(
                title: "Remove Worktree?",
                message: "\(tree.path)\n\n" + lines.joined(separator: "\n"),
                confirmTitle: assessment.needsForce ? "Remove and Discard Changes" : "Remove",
                isDestructive: assessment.needsForce,
                action: { [weak self] in
                    self?.runGitAction({ repo in
                        _ = try await repo.worktreeRemove(path: tree.path, force: assessment.needsForce)
                        return "Removed worktree \(URL(fileURLWithPath: tree.path).lastPathComponent)"
                    }, onSuccess: { [weak self] in self?.onWorktreesChanged?() })
                }
            )))
        }
    }

    func lockWorktree(_ tree: GitWorktree) {
        runGitAction({ repo in
            try await repo.worktreeLock(path: tree.path)
            return "Locked \(URL(fileURLWithPath: tree.path).lastPathComponent)"
        }, onSuccess: { [weak self] in self?.onWorktreesChanged?() })
    }

    func unlockWorktree(_ tree: GitWorktree) {
        runGitAction({ repo in
            try await repo.worktreeUnlock(path: tree.path)
            return "Unlocked \(URL(fileURLWithPath: tree.path).lastPathComponent)"
        }, onSuccess: { [weak self] in self?.onWorktreesChanged?() })
    }

    func pruneWorktrees() {
        runGitAction({ repo in
            try await repo.worktreePrune()
            return "Forgot worktrees whose folders are gone"
        }, onSuccess: { [weak self] in self?.onWorktreesChanged?() })
    }
}

/// Opening a repository or worktree folder: an open one comes forward, another gets its own window.
@MainActor
enum IDEGitRepositoryOpening {
    static func open(_ url: URL) {
        IDEWindowRegistry.shared.open(urls: [url], origin: .external)
    }
}
