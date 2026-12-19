import Foundation
import GitIntelligence

/// The operations the graph offers by drag and by menu: each is previewed first (what changes, which
/// commits, what would conflict, what is already published), confirmed, and revalidated at the moment
/// it runs, so what the user confirmed is what happens.
extension IDEGitStatusModel {
    /// Starts `action`: reads its preview and shows it. Nothing changes until the user confirms.
    func begin(_ action: IDEGitDropAction) {
        guard rootURL != nil else { return }
        Task { [weak self] in
            guard let self, let rootURL = self.rootURL,
                  let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            do {
                let preview: GitOperationPreview
                switch action {
                case .merge(let source, let destination): preview = try await repo.previewMerge(source: source, into: destination)
                case .rebase(let branch, let onto): preview = try await repo.previewRebase(branch, onto: onto)
                case .cherryPick(let commit, let destination): preview = try await repo.previewCherryPick(commit, onto: destination)
                case .moveBranch(let name, let target): preview = try await repo.previewMoveBranch(name, to: target)
                }
                let summary = IDEGitOperationSummary(
                    preview, currentBranch: self.currentBranch, hasLocalChanges: !self.changes.isEmpty)
                self.sheets.present(.operation(IDEGitOperationRequest(preview: preview, summary: summary)))
            } catch {
                self.fail((error as? LocalizedError)?.errorDescription ?? "\(error)")
            }
        }
    }

    /// Runs a confirmed preview. The names are checked against the hashes the user saw inside the same
    /// action, before anything is checked out or written; a branch that moved since refuses it.
    func perform(_ preview: GitOperationPreview) {
        afterSaving(before: "this operation") { [self] in
            switch preview.kind {
            case .merge:
                runIntegration("Merge", failureHint: nil) { repo in
                    try await repo.revalidate(preview)
                    try await Self.checkOutIfNeeded(preview.destinationName, in: repo)
                    return try await repo.merge(preview.sourceName, noFastForward: false)
                }
            case .rebase:
                runIntegration("Rebase", failureHint: nil) { repo in
                    try await repo.revalidate(preview)
                    try await Self.checkOutIfNeeded(preview.sourceName, in: repo)
                    return try await repo.rebase(onto: preview.destinationName)
                }
            case .cherryPick:
                runIntegrationAction("Cherry-pick") { repo in
                    try await repo.revalidate(preview)
                    try await Self.checkOutIfNeeded(preview.destinationName, in: repo)
                    return try await repo.cherryPick([preview.sourceHash])
                }
            case .moveBranch:
                runGitAction({ repo in
                    try await repo.moveBranch(preview.sourceName, to: preview.destinationHash, expecting: preview.sourceHash)
                    return "Moved \(preview.sourceName) to \(preview.destinationHash.prefix(7))"
                }, journal: "Move branch \(preview.sourceName)", onSuccess: { [weak self] in self?.noteRefsChanged() })
            }
        }
    }

    private nonisolated static func checkOutIfNeeded(_ branch: String, in repo: GitRepository) async throws {
        guard await repo.currentBranch() != branch else { return }
        _ = try await repo.switchBranch(branch)
    }
}
