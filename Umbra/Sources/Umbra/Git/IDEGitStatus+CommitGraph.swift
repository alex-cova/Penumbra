import Foundation
import GitIntelligence

extension IDEGitStatusModel {
    /// After the first history load of a repository (once per open), writes git's commit-graph cache
    /// when the repository is large and has none. Off the main actor and outside the mutation lane
    /// (it takes no index lock), never during a merge or rebase, never when the user turned it off or
    /// switched git's own use of it off. The command appears in the Git console like any other write.
    func scheduleCommitGraphIfNeeded() {
        guard IDEGitPreferences.writesCommitGraph, let rootURL, commitGraphCheckedRoot != rootURL.path else { return }
        commitGraphCheckedRoot = rootURL.path
        let generation = rootGeneration
        Task { [weak self] in
            guard let self, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            let outcome = await repo.ensureCommitGraph(minimumCommits: IDEGitPreferences.commitGraphMinimumCommits)
            guard self.rootGeneration == generation else { return }
            self.lastCommitGraphOutcome = outcome
        }
    }
}
