import Foundation
import Observation

/// Account → installation → repository → branch → folder. Choosing something higher up cancels
/// what was loading and clears everything below it.
@MainActor
@Observable
final class IDEGitHubBrowseModel {
    static let maximumFileBytes = 1024 * 1024

    let accounts: IDEGitHubAccounts
    private(set) var userID: Int64?
    private(set) var installations: [GitHubInstallation] = []
    private(set) var installationID: Int64?
    private(set) var repositories: [GitHubBrowseRepository] = []
    private(set) var repositoriesIncomplete = false
    var filter = ""
    private(set) var repository: GitHubBrowseRepository?
    private(set) var branches: [GitHubBranch] = []
    private(set) var branchesIncomplete = false
    private(set) var branch: String?
    private(set) var path: [String] = []
    private(set) var entries: [GitHubContentEntry] = []
    private(set) var isEmptyRepository = false
    private(set) var loading = false
    private(set) var failure: GitHubFailure?
    /// Why the last file could not be opened.
    private(set) var notice: String?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let cacheRoot: URL

    init(accounts: IDEGitHubAccounts, cacheRoot: URL = IDEGitHubBlobFiles.defaultCacheRoot) {
        self.accounts = accounts
        self.cacheRoot = cacheRoot
    }

    var visibleRepositories: [GitHubBrowseRepository] {
        filter.isEmpty ? repositories : repositories.filter { $0.fullName.localizedCaseInsensitiveContains(filter) }
    }

    /// Starts, and follows sign-ins and sign-outs while the sheet is open.
    func accountsChanged() {
        if let userID, accounts.identities.contains(where: { $0.id == userID }) { return }
        selectAccount(accounts.identities.count == 1 ? accounts.identities.first?.id : nil)
    }

    func selectAccount(_ id: Int64?) {
        userID = id
        installations = []
        clearInstallation()
        guard id != nil else { return stop() }
        load { model, context in
            let list = try await context.client.allPages(
                GitHubInstallationsPage.self, userID: context.userID, accounts: context.service
            ) { .installations(page: $0) }
            try Task.checkCancellation()
            model.installations = list.items
            if list.items.count == 1 { model.selectInstallation(list.items.first?.id) }
        }
    }

    func selectInstallation(_ id: Int64?) {
        clearInstallation()
        installationID = id
        guard let id else { return stop() }
        load { model, context in
            let list = try await context.client.allPages(
                GitHubInstallationRepositoriesPage.self, userID: context.userID, accounts: context.service
            ) { .installationRepositories(installationID: id, page: $0) }
            try Task.checkCancellation()
            model.repositories = list.items.compactMap(GitHubBrowseRepository.init)
                .sorted { $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending }
            model.repositoriesIncomplete = list.incomplete
        }
    }

    func selectRepository(_ selected: GitHubBrowseRepository?) {
        clearRepository()
        repository = selected
        guard let selected else { return stop() }
        load { model, context in
            let list = try await context.client.allPages(
                [GitHubBranch].self, userID: context.userID, accounts: context.service
            ) { .branches(selected.remote, page: $0) }
            try Task.checkCancellation()
            model.branches = list.items
            model.branchesIncomplete = list.incomplete
            model.isEmptyRepository = list.items.isEmpty
            let initial = list.items.first { $0.name == selected.defaultBranch } ?? list.items.first
            if let initial { model.selectBranch(initial.name) }
        }
    }

    func selectBranch(_ name: String) {
        branch = name
        show([])
    }

    func open(_ entry: GitHubContentEntry) {
        guard entry.kind == .directory else { return }
        show(path + [entry.name])
    }

    func goUp() {
        guard !path.isEmpty else { return }
        show(Array(path.dropLast()))
    }

    /// The cached copy of a regular file, or nil with ``notice`` or ``failure`` saying why.
    func file(_ entry: GitHubContentEntry) async -> URL? {
        notice = nil
        failure = nil
        guard entry.kind == .file else {
            notice = "Symbolic links and submodules can’t be opened here."
            return nil
        }
        guard entry.size <= Self.maximumFileBytes else {
            notice = "\(entry.name) is larger than 1 MB. Clone the repository to view it."
            return nil
        }
        guard let context, let repository, let commit else { return nil }
        let target = path + [entry.name]
        let started = generation
        do {
            let result = try await context.client.read(
                GitHubContentPayload.self, .contents(repository.remote, path: target, ref: commit),
                userID: context.userID, accounts: context.service
            )
            guard started == generation, !Task.isCancelled else { return nil }
            guard result.value.type == "file", result.value.encoding == "base64",
                  let encoded = result.value.content,
                  let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                  data.count <= Self.maximumFileBytes
            else {
                notice = "GitHub didn’t return \(entry.name) as a file. Clone the repository to view it."
                return nil
            }
            return IDEGitHubBlobFiles.write(
                data, remote: repository.remote, commit: commit, path: target, cacheRoot: cacheRoot
            )
        } catch {
            if started == generation { failure = GitHubFailure(error) }
            return nil
        }
    }

    func retry() {
        if repository != nil, branch != nil { show(path) }
        else if let repository { selectRepository(repository) }
        else if let installationID { selectInstallation(installationID) }
        else { selectAccount(userID) }
    }

    func stop() {
        task?.cancel()
        task = nil
        generation += 1
        loading = false
    }

    // MARK: Loading

    private struct Context {
        let client: GitHubReadClient
        let service: IDEGitHubAccounts.Service
        let userID: Int64
    }

    private var context: Context? {
        guard let userID, let client = accounts.readClient, let service = accounts.service else { return nil }
        return Context(client: client, service: service, userID: userID)
    }

    private var commit: String? { branches.first { $0.name == branch }?.commit.sha }

    private func show(_ target: [String]) {
        path = target
        entries = []
        guard let repository, let commit else { return stop() }
        load { model, context in
            let result = try await context.client.read(
                [GitHubContentPayload].self, .contents(repository.remote, path: target, ref: commit),
                userID: context.userID, accounts: context.service
            )
            try Task.checkCancellation()
            model.entries = result.value.compactMap(\.entry).sorted {
                if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    private func load(_ body: @escaping @MainActor (IDEGitHubBrowseModel, Context) async throws -> Void) {
        stop()
        failure = nil
        notice = nil
        guard let context else { return }
        loading = true
        let started = generation
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await body(self, context)
            } catch {
                if !Task.isCancelled, started == generation { failure = GitHubFailure(error) }
            }
            // `body` may have started the next step, which owns the flag from then on.
            if started == generation { loading = false }
        }
    }

    private func clearInstallation() {
        installationID = nil
        repositories = []
        repositoriesIncomplete = false
        filter = ""
        clearRepository()
    }

    private func clearRepository() {
        repository = nil
        branches = []
        branchesIncomplete = false
        branch = nil
        path = []
        entries = []
        isEmptyRepository = false
        failure = nil
        notice = nil
    }
}
