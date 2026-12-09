import Foundation
import GitIntelligence

/// The body of a repository creation. `organization` picks the route and is not sent.
struct GitHubNewRepository: Encodable, Equatable, Sendable {
    let name: String
    let description: String
    let isPrivate: Bool
    let organization: String?

    enum CodingKeys: String, CodingKey {
        case name, description
        case isPrivate = "private"
    }
}

/// Exactly what the person confirmed.
struct GitHubPublishIntent: Equatable, Sendable {
    let userID: Int64
    let accountRevision: Int
    let owner: String
    let repository: GitHubNewRepository
    let remoteName: String
    let cloneProtocol: GitHubCloneProtocol
    let localRepository: GitRepositoryID
    let branch: String
    let commit: String
}

/// Permission to carry out one intent, once, soon after it was given.
@MainActor
final class GitHubApproval {
    static let lifetime: TimeInterval = 120

    let intent: GitHubPublishIntent
    private let expires: Date
    private var used = false

    init(_ intent: GitHubPublishIntent, now: Date) {
        self.intent = intent
        expires = now.addingTimeInterval(Self.lifetime)
    }

    func consume(now: Date) -> Bool {
        guard !used, now < expires else { return false }
        used = true
        return true
    }
}

enum GitHubPublishError: Error, Equatable {
    case approvalExpired
    case changedSinceConfirmation
    case notTrusted
    case nameTaken
    case visibilityDiffers
    case remoteTaken(String)
    case pushesElsewhere(String)
    case git(String)
    case github(GitHubFailure)

    var message: String {
        switch self {
        case .approvalExpired: "The confirmation is no longer valid. Review the details and confirm again."
        case .changedSinceConfirmation:
            "The account, branch or commit changed since you confirmed. Review the details and confirm again."
        case .notTrusted: "Not published: this repository was not trusted to run its hooks and configured programs."
        case .nameTaken:
            "A repository with that name already exists and isn’t an empty one Umbra can use. Choose another name."
        case .visibilityDiffers:
            "The repository on GitHub doesn’t have the visibility you chose, so nothing was pushed. Check it on GitHub."
        case .remoteTaken(let name): "The remote “\(name)” already points somewhere else. Choose another remote name."
        case .pushesElsewhere(let name):
            "Git would push “\(name)” somewhere other than this repository, so nothing was pushed. A pushurl or "
                + "url.*.pushInsteadOf setting does this; check `git remote get-url --push --all \(name)`."
        case .git(let message): message
        case .github(let failure): failure.message
        }
    }
}

/// The local branch being published.
struct GitHubPublishHead: Equatable, Sendable {
    let branch: String
    let commit: String
    let commitCount: Int
}

/// What publishing needs from the window's repository.
@MainActor
protocol GitHubPublishWorkspace: AnyObject {
    var repositoryID: GitRepositoryID? { get }
    /// Nil with no commit yet, or a detached HEAD.
    func head() async -> GitHubPublishHead?
    func remotes() async throws -> [GitRemote]
    func confirmTrusted() async -> Bool
    func addRemote(name: String, url: String) async throws
    /// Every address a push to `remote` would go to, as git rewrites them.
    func pushURLs(remote: String) async throws -> [String]
    /// Pushes `commit` to `branch` on `remote` and tracks it, only while the remote still pushes to
    /// exactly `destinations`.
    func push(remote: String, branch: String, commit: String, destinations: [String]) async throws
    func cancel()
}
