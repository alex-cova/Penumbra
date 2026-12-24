import Foundation
import GitIntelligence

extension IDEAgentController {
    /// Whether the selected chat works in a worktree Umbra created, rather than the project folder.
    var isWorktreeChat: Bool { selected.rootOverride != nil }

    /// Starts a chat in a fresh worktree: a folder under Application Support on a new branch named
    /// from `title`. Reserve its tab before Git starts so subsequent selection changes are harmless.
    func startWorktreeConversation(title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host, let root = host.agentProjectRoot else {
            selected.appendNotice("Open a project folder first; a worktree needs a Git repository.")
            return
        }
        let reusable = selected.isEmpty && !selected.isRunning && selected.rootOverride == nil
            && !selected.changingWorktree && !selected.worktreeSetupFailed
        let target = reusable ? selected : addConversation()
        let identity = target.conversationID
        target.changingWorktree = true
        target.appendNotice("Creating worktree…")
        Task {
            defer {
                if target.conversationID == identity, conversations.contains(where: { $0 === target }) {
                    target.worktreeSetupFailed = target.rootOverride == nil
                    target.changingWorktree = false
                }
            }
            let repository = await GitRepository.discover(from: root, runner: host.agentGitRunner())
            guard target.conversationID == identity, conversations.contains(where: { $0 === target }),
                  projectRoot == root else { return }
            guard let repository else {
                target.appendNotice("This folder isn't a Git repository. No worktree created. Start a new thread to continue.")
                return
            }
            // Filling the new folder runs the repository's checkout hook and filters.
            guard await host.agentConfirmGitTrust(repository) else {
                target.appendNotice("This repository was not trusted. No worktree created. Start a new thread to continue.")
                return
            }
            guard target.conversationID == identity, conversations.contains(where: { $0 === target }),
                  projectRoot == root else { return }
            do {
                let (path, branch) = try await worktreeStore.create(
                    repository: repository, title: name.isEmpty ? "worktree" : name)
                guard target.conversationID == identity, projectRoot == root,
                      conversations.contains(where: { $0 === target }) else {
                    // Never delete a checkout automatically after it becomes visible on disk.
                    showToast(.init(title: "Worktree retained", detail: path.path))
                    return
                }
                target.rootOverride = path
                if !name.isEmpty { target.customTitle = String(name.prefix(80)) }
                target.appendNotice("Working in a worktree on \(branch).")
            } catch {
                if target.conversationID == identity {
                    target.appendError("Worktree creation failed. Start a new thread to continue. " + error.localizedDescription)
                }
            }
        }
    }

    /// Removes the selected chat's worktree and deletes its branch, after the caller confirmed.
    /// Only a path from the manifest is ever removed. The chat keeps its transcript and goes back
    /// to the project folder.
    func discardWorktreeConversation() {
        let target = selected
        guard !target.isRunning, !target.isCompacting, !target.changingWorktree, target.delegation == nil else {
            return
        }
        guard let path = target.rootOverride else {
            target.appendNotice("This chat is not in a worktree.")
            return
        }
        guard let host, let root = host.agentProjectRoot else {
            target.appendError("Open a project folder first; only then can its worktree be removed.")
            return
        }
        target.changingWorktree = true
        Task {
            defer { target.changingWorktree = false }
            guard let repository = await GitRepository.discover(from: root, runner: host.agentGitRunner()) else {
                target.appendError("This project is not inside a Git repository.")
                return
            }
            guard target.rootOverride == path, projectRoot == root,
                  conversations.contains(where: { $0 === target }) else { return }
            do {
                let report = try await worktreeStore.discard(repository: repository, path: path.path)
                guard target.rootOverride == path else { return }
                target.rootOverride = nil
                target.appendNotice(report + " This chat now uses the project folder.")
            } catch {
                target.appendError(error.localizedDescription)
            }
        }
    }
}
