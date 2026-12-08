import Foundation

/// An installation of Umbra's GitHub App that the signed-in user can see.
struct GitHubInstallation: Decodable, Equatable, Sendable {
    struct Account: Decodable, Equatable, Sendable {
        let login: String
        let type: String
    }

    let id: Int64
    let account: Account
    let repositorySelection: String

    enum CodingKeys: String, CodingKey {
        case id, account
        case repositorySelection = "repository_selection"
    }

    /// The page where the installation's repository access is chosen.
    var settingsURL: URL? {
        guard id > 0 else { return nil }
        guard account.type == "Organization" else {
            return URL(string: "https://github.com/settings/installations/\(id)")
        }
        let login = account.login
        guard (1...39).contains(login.utf8.count), login.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        return URL(string: "https://github.com/organizations/\(login)/settings/installations/\(id)")
    }
}

struct GitHubInstallationsPage: GitHubListPayload, Sendable {
    let installations: [GitHubInstallation]
    var items: [GitHubInstallation] { installations }
}

struct GitHubInstallationRepositoriesPage: GitHubListPayload, Sendable {
    struct Repository: Decodable, Equatable, Sendable {
        let id: Int64
        let fullName: String
        var description: String?
        var isPrivate: Bool?
        var defaultBranch: String?

        enum CodingKeys: String, CodingKey {
            case id, description
            case fullName = "full_name"
            case isPrivate = "private"
            case defaultBranch = "default_branch"
        }
    }

    let repositories: [Repository]
    var items: [Repository] { repositories }
}

/// Whether the GitHub App can act on a repository. Reading public metadata proves nothing about this.
enum GitHubAppAccess: Equatable, Sendable {
    case covered
    case installationRequired(owner: String)
    case repositoryNotSelected(GitHubInstallation)
    /// GitHub holds more than Umbra reads, or the check itself failed.
    case unconfirmed
}

extension GitHubReadClient {
    func appAccess<C: Clock>(
        to remote: GitHubRemote, userID: Int64, accounts: GitHubAccounts<C>
    ) async throws -> GitHubAppAccess where C.Duration == Duration {
        let installations = try await allPages(GitHubInstallationsPage.self, userID: userID, accounts: accounts) {
            .installations(page: $0)
        }
        guard let installation = installations.items.first(where: { $0.account.login.lowercased() == remote.owner })
        else {
            return installations.incomplete ? .unconfirmed : .installationRequired(owner: remote.owner)
        }
        if installation.repositorySelection == "all" { return .covered }
        let id = installation.id
        let repositories = try await allPages(
            GitHubInstallationRepositoriesPage.self, userID: userID, accounts: accounts
        ) { .installationRepositories(installationID: id, page: $0) }
        let name = "\(remote.owner)/\(remote.repository)"
        if repositories.items.contains(where: { $0.fullName.lowercased() == name }) { return .covered }
        return repositories.incomplete ? .unconfirmed : .repositoryNotSelected(installation)
    }
}
