import Foundation
import GitIntelligence

/// Publishing's view of the window's repository. Changes go through `runGitAction`, so they get
/// the trust gate, the mutation lane, credentials, progress and Cancel like any other git action.
@MainActor
final class IDEGitHubPublishWorkspace: GitHubPublishWorkspace {
    private weak var status: IDEGitStatusModel?
    private var pushing = false

    init(status: IDEGitStatusModel) {
        self.status = status
    }

    var repositoryID: GitRepositoryID? { status?.repository?.id }

    func head() async -> GitHubPublishHead? {
        guard let repository = status?.repository, case .branch(let branch) = repository.state().head,
              let commit = await repository.headCommit()
        else { return nil }
        let count = (try? await repository.commits(in: branch, limit: 200).count) ?? 0
        return GitHubPublishHead(branch: branch, commit: commit, commitCount: count)
    }

    func remotes() async throws -> [GitRemote] {
        guard let repository = status?.repository else { throw CancellationError() }
        return try await repository.remoteDetailsResult()
    }

    func confirmTrusted() async -> Bool {
        guard let status, let repository = status.repository else { return false }
        return await status.confirmTrusted(repository)
    }

    func addRemote(name: String, url: String) async throws {
        try await run(network: false) { repository in
            try await repository.addRemote(name: name, url: url)
            return "Added remote \(name)"
        }
    }

    func pushURLs(remote: String) async throws -> [String] {
        guard let repository = status?.repository else { throw CancellationError() }
        return try await repository.pushURLs(remote: remote)
    }

    func push(remote: String, branch: String, commit: String, destinations: [String]) async throws {
        pushing = true
        defer { pushing = false }
        // The commit, not the branch name: the branch may move while this waits.
        let options = GitPushOptions(remote: remote, source: commit, targetBranch: branch)
        try await run(network: true) { repository in
            guard try await repository.pushURLs(remote: remote) == destinations else {
                throw GitError.invalidRequest("The push address of “\(remote)” changed, so nothing was pushed.")
            }
            let summary = IDEGitSupport.pushSummary(try await repository.push(options))
            // `push --set-upstream` records nothing when the source is a commit.
            try await repository.setUpstream(branch: branch, remote: remote)
            return summary
        }
    }

    func cancel() {
        if pushing { status?.cancelNetworkActions() }
    }

    private func run(
        network: Bool, _ action: @escaping @Sendable (GitRepository) async throws -> String
    ) async throws {
        guard let status, status.repository != nil else { throw CancellationError() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            status.runGitAction(
                action, network: network,
                onSuccess: { continuation.resume() },
                onFailure: { continuation.resume(throwing: GitHubPublishError.git($0)) },
                onCancel: { continuation.resume(throwing: CancellationError()) }
            )
        }
    }
}
