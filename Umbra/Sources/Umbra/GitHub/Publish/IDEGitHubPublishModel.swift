import Foundation
import Observation

/// Publishing in three steps: create the repository, add the remote, push. A step that finished
/// is remembered, so a failed publish resumes where it stopped. It never commits and never deletes.
@MainActor
@Observable
final class IDEGitHubPublishModel {
    struct Owner: Equatable, Identifiable {
        let login: String
        let isOrganization: Bool

        var id: String { login }
    }

    enum Step: Int, Comparable {
        case none, created, remoteAdded, pushed

        static func < (left: Step, right: Step) -> Bool { left.rawValue < right.rawValue }
    }

    let accounts: IDEGitHubAccounts
    private(set) var userID: Int64?
    private(set) var owners: [Owner] = []
    var owner = ""
    var name: String
    var details = ""
    var isPrivate = true
    var remoteName = "origin"
    var cloneProtocol = GitHubCloneProtocol.https
    private(set) var head: GitHubPublishHead?
    private(set) var loaded = false
    private(set) var running = false
    private(set) var step = Step.none
    /// `Owner/Name` as GitHub spells it, once the repository exists.
    private(set) var fullName: String?
    private(set) var reusedExisting = false
    private(set) var failure: GitHubPublishError?

    @ObservationIgnored private let workspace: any GitHubPublishWorkspace
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var task: Task<Void, Never>?

    init(
        accounts: IDEGitHubAccounts, workspace: any GitHubPublishWorkspace, folderName: String,
        now: @escaping () -> Date = { Date() }
    ) {
        self.accounts = accounts
        self.workspace = workspace
        self.now = now
        name = String(folderName.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" }.prefix(100))
    }

    // MARK: Preparing

    func load() async {
        head = await workspace.head()
        let taken = Set(((try? await workspace.remotes()) ?? []).map(\.name))
        if step < .remoteAdded, taken.contains(remoteName) { remoteName = "github" }
        loaded = true
        if userID == nil, accounts.identities.count == 1 { await selectAccount(accounts.identities.first?.id) }
    }

    /// The account's own namespace, then the organizations the app is installed on.
    func selectAccount(_ id: Int64?) async {
        guard step == .none, !running else { return }
        userID = id
        owners = []
        owner = ""
        failure = nil
        guard let id, let login = accounts.identities.first(where: { $0.id == id })?.login else { return }
        owners = [Owner(login: login, isOrganization: false)]
        owner = login
        guard let client = accounts.readClient, let service = accounts.service else { return }
        do {
            let installations = try await client.allPages(
                GitHubInstallationsPage.self, userID: id, accounts: service
            ) { .installations(page: $0) }
            guard userID == id else { return }
            owners += installations.items.filter { $0.account.type == "Organization" }
                .map { Owner(login: $0.account.login, isOrganization: true) }
        } catch {
            guard userID == id else { return }
            failure = .github(GitHubFailure(error))
        }
    }

    var isValid: Bool {
        let remoteIsValid = !remoteName.isEmpty && remoteName.first != "-" && remoteName.first != "."
            && !remoteName.hasSuffix(".lock")
            && remoteName.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        return userID != nil && owners.contains { $0.login == owner } && target(owner, name) != nil
            && remoteIsValid && head != nil && !running && step != .pushed
    }

    // MARK: Publishing

    /// The person pressed Publish (or Resume): permission for what is on screen now.
    func approve() -> GitHubApproval? {
        guard isValid, let userID, let head, let repository = workspace.repositoryID,
              let selected = owners.first(where: { $0.login == owner })
        else { return nil }
        let intent = GitHubPublishIntent(
            userID: userID, accountRevision: accounts.revision, owner: selected.login,
            repository: GitHubNewRepository(
                name: name, description: String(details.prefix(350)), isPrivate: isPrivate,
                organization: selected.isOrganization ? selected.login : nil
            ),
            remoteName: remoteName, cloneProtocol: cloneProtocol, localRepository: repository,
            branch: head.branch, commit: head.commit
        )
        return GitHubApproval(intent, now: now())
    }

    func start(_ approval: GitHubApproval) {
        guard !running else { return }
        task = Task { await publish(approval) }
    }

    func publish(_ approval: GitHubApproval) async {
        guard !running else { return }
        running = true
        failure = nil
        defer { running = false }
        let intent = approval.intent
        do {
            // Asked first: a refusal must not leave an empty repository behind on GitHub.
            guard await workspace.confirmTrusted() else { throw GitHubPublishError.notTrusted }
            guard approval.consume(now: now()) else { throw GitHubPublishError.approvalExpired }
            try await requireUnchanged(intent)
            try await create(intent)
            try await addRemote(intent)
            let destinations = try await pushDestinations(intent)
            try await requireUnchanged(intent)
            try await workspace.push(
                remote: intent.remoteName, branch: intent.branch, commit: intent.commit, destinations: destinations
            )
            step = .pushed
        } catch is CancellationError {
        } catch let error as GitHubPublishError {
            failure = error
        } catch {
            failure = .github(GitHubFailure(error))
        }
        // The commit count and branch on screen are what a Resume would confirm.
        if step != .pushed { head = await workspace.head() }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if running { workspace.cancel() }
    }

    private func requireUnchanged(_ intent: GitHubPublishIntent) async throws {
        try Task.checkCancellation()
        let current = await workspace.head()
        guard accounts.revision == intent.accountRevision, workspace.repositoryID == intent.localRepository,
              current?.branch == intent.branch, current?.commit == intent.commit
        else { throw GitHubPublishError.changedSinceConfirmation }
    }

    private func create(_ intent: GitHubPublishIntent) async throws {
        guard let service = accounts.service, let transport = accounts.transport,
              let remote = target(intent.owner, intent.repository.name)
        else {
            throw GitHubPublishError.github(.invalidInput)
        }
        if step >= .created {
            // Created earlier. An installation limited to selected repositories may not see it.
            do {
                try verify(try await read(remote, intent), intent)
            } catch GitHubTransportError.httpStatus(403), GitHubTransportError.httpStatus(404) {
            }
            return
        }
        let token = try await service.accessToken(userID: intent.userID)
        try Task.checkCancellation()
        do {
            let created = try await transport.createRepository(intent.repository, accessToken: token)
            let spelled = try spelledName(created, intent)
            // Checked before the step counts, so a Resume can never push past a mismatch.
            try verify(created, intent)
            fullName = spelled
            step = .created
        } catch let error as GitHubTransportError {
            switch error {
            case .connectionFailed, .invalidPayload, .httpStatus(422), .httpStatus(500...599):
                try await adopt(remote, intent, after: error)
            default:
                throw error
            }
        }
    }

    /// The request may have succeeded, or the name was taken. Only an empty repository with the
    /// chosen owner, name and visibility is used.
    private func adopt(
        _ remote: GitHubRemote, _ intent: GitHubPublishIntent, after creationError: GitHubTransportError
    ) async throws {
        let existing: GitHubRepositoryMetadata
        do {
            existing = try await read(remote, intent)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Nothing to be seen there: report what the creation said.
            throw GitHubPublishError.github(GitHubFailure(creationError))
        }
        let spelled = try spelledName(existing, intent)
        try verify(existing, intent)
        guard let client = accounts.readClient, let service = accounts.service else { throw creationError }
        let branches = try await client.allPages(
            [GitHubBranch].self, userID: intent.userID, accounts: service, maximumPages: 1
        ) { .branches(remote, page: $0) }
        guard branches.items.isEmpty else { throw GitHubPublishError.nameTaken }
        fullName = spelled
        reusedExisting = true
        step = .created
    }

    private func read(_ remote: GitHubRemote, _ intent: GitHubPublishIntent) async throws -> GitHubRepositoryMetadata {
        guard let client = accounts.readClient, let service = accounts.service else {
            throw GitHubAccountError.signedOut
        }
        return try await client.repository(remote, userID: intent.userID, accounts: service)
    }

    private func spelledName(_ metadata: GitHubRepositoryMetadata, _ intent: GitHubPublishIntent) throws -> String {
        guard metadata.fullName.lowercased() == "\(intent.owner)/\(intent.repository.name)".lowercased() else {
            throw GitHubPublishError.nameTaken
        }
        return metadata.fullName
    }

    private func verify(_ metadata: GitHubRepositoryMetadata, _ intent: GitHubPublishIntent) throws {
        guard metadata.visibility == (intent.repository.isPrivate ? "private" : "public") else {
            throw GitHubPublishError.visibilityDiffers
        }
    }

    private func addRemote(_ intent: GitHubPublishIntent) async throws {
        try Task.checkCancellation()
        guard let fullName else { throw GitHubPublishError.github(.serverFailure) }
        let url = switch intent.cloneProtocol {
        case .https: "https://github.com/\(fullName).git"
        case .ssh: "git@github.com:\(fullName).git"
        }
        if let existing = try await workspace.remotes().first(where: { $0.name == intent.remoteName }) {
            // By repository, not by spelling: `url.*.insteadOf` rewrites what git reports.
            guard names(existing.fetchURL, fullName) else {
                throw GitHubPublishError.remoteTaken(intent.remoteName)
            }
        } else {
            try await workspace.addRemote(name: intent.remoteName, url: url)
        }
        step = .remoteAdded
    }

    /// Where the push would go. All of it must be the repository the person confirmed.
    private func pushDestinations(_ intent: GitHubPublishIntent) async throws -> [String] {
        try Task.checkCancellation()
        let destinations = try await workspace.pushURLs(remote: intent.remoteName)
        guard let fullName, !destinations.isEmpty, destinations.allSatisfy({ names($0, fullName) }) else {
            throw GitHubPublishError.pushesElsewhere(intent.remoteName)
        }
        return destinations
    }

    private func names(_ address: String, _ fullName: String) -> Bool {
        let expected = GitHubRemote(fetchURL: "https://github.com/\(fullName)")
        return expected != nil && GitHubRemote(fetchURL: address) == expected
    }

    private func target(_ owner: String, _ name: String) -> GitHubRemote? {
        guard let remote = GitHubRemote(fetchURL: "https://github.com/\(owner)/\(name)"),
              remote.repository == name.lowercased()
        else { return nil }
        return remote
    }
}
