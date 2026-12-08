import Foundation
import GitIntelligence
import Observation

@MainActor
@Observable
final class IDEGitHubWorkspaceModel {
    struct Remote: Hashable, Identifiable {
        let name: String
        let repository: GitHubRemote

        var id: String { name }
    }

    private(set) var remotes: [Remote] = []
    private(set) var discovering = false
    private(set) var remoteReadFailed = false
    private(set) var metadata: GitHubRepositoryMetadata?
    private(set) var loading = false
    private(set) var failure: GitHubFailure?
    private(set) var access: GitHubAppAccess?
    private(set) var selectedRemote: String?
    private var selectedAccount: Int64?
    private(set) var requestRevision: Int?

    @ObservationIgnored var hints = GitHubAccountHints()
    @ObservationIgnored private var repository: GitRepository?
    @ObservationIgnored private var upstream: String?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var metadataTask: Task<Void, Never>?
    @ObservationIgnored private var needsDiscovery = true
    @ObservationIgnored private var explicitlySelectedRemote = false

    func updateRepository(_ repository: GitRepository?, upstream: String?) {
        if self.repository?.id != repository?.id {
            resetDiscovery()
            selectedAccount = nil
            self.repository = repository
            self.upstream = upstream
            discoverIfNeeded()
        } else if self.upstream != upstream {
            self.upstream = upstream
            if !explicitlySelectedRemote, selectedRemote != preferredRemote {
                cancelMetadata()
                selectedRemote = preferredRemote
            }
        }
    }

    func activate() {
        active = true
        discoverIfNeeded()
    }

    func deactivate() {
        active = false
        cancelMetadata()
        if discoveryTask != nil {
            discoveryTask?.cancel()
            discoveryTask = nil
            discovering = false
            needsDiscovery = true
        }
    }

    func refreshRemotes() {
        resetDiscovery()
        discoverIfNeeded()
    }

    /// Rereads the remotes after a config write, keeping the selection and details that still apply.
    /// A hidden pane waits until it is shown again.
    func noteGitConfigChanged() {
        needsDiscovery = true
        // A read already under way may have seen the old file.
        discoveryTask?.cancel()
        discoveryTask = nil
        discoverIfNeeded()
    }

    func selectRemote(_ name: String?) {
        cancelMetadata()
        explicitlySelectedRemote = name != nil
        selectedRemote = name
    }

    func selectAccount(_ id: Int64?) {
        cancelMetadata()
        selectedAccount = id
    }

    func loadMetadata(using accounts: IDEGitHubAccounts) async {
        guard active, !Task.isCancelled else { return }
        cancelMetadata()
        guard
              let remote = remotes.first(where: { $0.name == selectedRemote }),
              let account = accountID(accounts.identities),
              let service = accounts.service, let client = accounts.readClient
        else { return }

        loading = true
        let revision = accounts.revision
        requestRevision = revision
        let operation = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.loading = false }
            }
            @MainActor func isCurrent() -> Bool { !Task.isCancelled && accounts.revision == revision }
            @MainActor func appAccess() async -> GitHubAppAccess {
                (try? await client.appAccess(to: remote.repository, userID: account, accounts: service)) ?? .unconfirmed
            }
            do {
                let value = try await client.repository(remote.repository, userID: account, accounts: service)
                guard isCurrent() else { return }
                self?.metadata = value
                self?.loading = false
                let access = await appAccess()
                guard isCurrent() else { return }
                self?.access = access
            } catch {
                var failure = GitHubFailure(error)
                guard isCurrent(), failure != .cancelled else { return }
                // A private repository the app cannot see answers 404, so ask why.
                if failure == .notFoundOrHidden || failure == .insufficientPermission {
                    switch await appAccess() {
                    case .installationRequired(let owner): failure = .installationRequired(owner: owner)
                    case .repositoryNotSelected(let installation): failure = .repositoryNotSelected(installation)
                    case .covered, .unconfirmed: break
                    }
                    guard isCurrent() else { return }
                }
                self?.failure = failure
            }
        }
        metadataTask = operation
        await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    func accountID(_ identities: [GitHubIdentity]) -> Int64? {
        if let selectedAccount {
            return identities.contains(where: { $0.id == selectedAccount }) ? selectedAccount : nil
        }
        if identities.count == 1 { return identities.first?.id }
        // The account the repository was cloned with, while it is still signed in.
        guard let remote = remotes.first(where: { $0.name == selectedRemote }),
              let hint = hints.account(for: remote.repository)
        else { return nil }
        return identities.contains(where: { $0.id == hint }) ? hint : nil
    }

    private var preferredRemote: String? {
        if let upstream, let tracking = remotes.filter({ upstream.hasPrefix($0.name + "/") })
            .max(by: { $0.name.count < $1.name.count }) {
            return tracking.name
        }
        return remotes.count == 1 ? remotes.first?.name : nil
    }

    private func discoverIfNeeded() {
        guard active, needsDiscovery, let repository else { return }
        needsDiscovery = false
        discovering = true
        discoveryTask = Task { [weak self] in
            let result: [GitRemote]?
            do { result = try await repository.remoteDetailsResult() } catch { result = nil }
            guard let self, !Task.isCancelled else { return }
            self.apply((result ?? []).compactMap { remote in
                GitHubRemote(fetchURL: remote.fetchURL).map { Remote(name: remote.name, repository: $0) }
            })
            self.remoteReadFailed = result == nil
            self.discovering = false
            self.discoveryTask = nil
        }
    }

    private func apply(_ found: [Remote]) {
        let previous = remotes.first { $0.name == selectedRemote }
        remotes = found
        if explicitlySelectedRemote, !found.contains(where: { $0.name == selectedRemote }) {
            explicitlySelectedRemote = false
        }
        let selection = explicitlySelectedRemote ? selectedRemote : preferredRemote
        // Details belong to a repository, not to a remote name.
        if previous != found.first(where: { $0.name == selection }) { cancelMetadata() }
        selectedRemote = selection
    }

    private func cancelMetadata() {
        metadataTask?.cancel()
        metadataTask = nil
        loading = false
        metadata = nil
        failure = nil
        access = nil
        requestRevision = nil
    }

    private func resetDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        discovering = false
        needsDiscovery = true
        explicitlySelectedRemote = false
        selectedRemote = nil
        remotes = []
        remoteReadFailed = false
        cancelMetadata()
    }
}
