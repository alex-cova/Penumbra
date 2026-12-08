import Foundation

struct GitHubBranch: Decodable, Equatable, Sendable {
    struct Commit: Decodable, Equatable, Sendable {
        let sha: String
    }

    let name: String
    let commit: Commit
}

/// A repository the installation grants. Names and descriptions are remote text: show them plainly.
struct GitHubBrowseRepository: Equatable, Identifiable, Sendable {
    let id: Int64
    let remote: GitHubRemote
    let fullName: String
    let description: String?
    let isPrivate: Bool
    let defaultBranch: String?

    init?(_ repository: GitHubInstallationRepositoriesPage.Repository) {
        guard let remote = GitHubRemote(fetchURL: "https://github.com/\(repository.fullName)") else { return nil }
        id = repository.id
        self.remote = remote
        fullName = repository.fullName
        description = repository.description.map { String($0.prefix(200)) }
        isPrivate = repository.isPrivate ?? false
        defaultBranch = repository.defaultBranch
    }
}

enum GitHubCloneProtocol: String, CaseIterable, Identifiable {
    case https, ssh

    static let defaultsKey = "umbra.github.cloneProtocol"

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }

    /// Built from the validated names. Server-supplied clone URLs are never used.
    func url(for remote: GitHubRemote) -> String {
        switch self {
        case .https: "https://github.com/\(remote.owner)/\(remote.repository).git"
        case .ssh: "git@github.com:\(remote.owner)/\(remote.repository).git"
        }
    }
}

struct GitHubContentEntry: Equatable, Identifiable, Sendable {
    enum Kind: Sendable { case directory, file, symlink, submodule }

    let name: String
    let kind: Kind
    let size: Int

    var id: String { name }
}

/// One entry of a Contents response.
struct GitHubContentPayload: Decodable, Sendable {
    let type: String
    let name: String
    let size: Int
    let content: String?
    let encoding: String?
    /// Only its absence is read: a directory listing calls a submodule a "file" without one.
    /// It is never requested.
    let downloadURL: String?

    enum CodingKeys: String, CodingKey {
        case type, name, size, content, encoding
        case downloadURL = "download_url"
    }

    var entry: GitHubContentEntry? {
        let kind: GitHubContentEntry.Kind
        switch type {
        case "dir": kind = .directory
        case "file": kind = downloadURL == nil ? .submodule : .file
        case "symlink": kind = .symlink
        case "submodule": kind = .submodule
        default: return nil
        }
        return GitHubContentEntry(name: name, kind: kind, size: size)
    }
}
