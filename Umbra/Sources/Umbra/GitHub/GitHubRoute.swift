import Foundation

/// The reviewed REST reads. Callers name a route; they never supply a path or a URL.
enum GitHubRoute: Hashable, Sendable {
    case repository(GitHubRemote)
    case installations(page: Int)
    case installationRepositories(installationID: Int64, page: Int)
    case branches(GitHubRemote, page: Int)
    /// `path` holds one component per element, empty for the repository root. `ref` is a commit SHA.
    case contents(GitHubRemote, path: [String], ref: String)

    static let pageSize = 100

    var page: Int? {
        switch self {
        case .installations(let page), .installationRepositories(_, let page), .branches(_, let page): page
        case .repository, .contents: nil
        }
    }

    func url() throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        switch self {
        case .repository(let remote):
            components.path = Self.base(remote)
        case .installations(let page):
            components.path = "/user/installations"
            components.queryItems = try Self.paging(page)
        case .installationRepositories(let id, let page):
            guard id > 0 else { throw GitHubTransportError.invalidRequest }
            components.path = "/user/installations/\(id)/repositories"
            components.queryItems = try Self.paging(page)
        case .branches(let remote, let page):
            components.path = Self.base(remote) + "/branches"
            components.queryItems = try Self.paging(page)
        case .contents(let remote, let path, let ref):
            guard path.count <= 64, path.allSatisfy(Self.isSafeComponent), Self.isObjectID(ref) else {
                throw GitHubTransportError.invalidRequest
            }
            components.path = ([Self.base(remote), "contents"] + path).joined(separator: "/")
            components.queryItems = [URLQueryItem(name: "ref", value: ref)]
        }
        guard let url = components.url else { throw GitHubTransportError.invalidRequest }
        return url
    }

    /// Reads a `Link` header. Only the page number is taken from it: the next request is built
    /// from the route, so a server-supplied URL is never requested. `truncated` means GitHub
    /// offered a next page that did not pass these checks.
    func nextPage(linkHeader: String?) -> (page: Int?, truncated: Bool) {
        guard let current = page, let linkHeader else { return (nil, false) }
        let next = linkHeader.split(separator: ",").first { entry in
            entry.split(separator: ";").dropFirst().contains {
                $0.trimmingCharacters(in: .whitespaces) == #"rel="next""#
            }
        }
        guard let next else { return (nil, false) }
        let target = next.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard target.hasPrefix("<"), target.hasSuffix(">"),
              let components = URLComponents(string: String(target.dropFirst().dropLast())),
              components.scheme == "https", components.host == "api.github.com",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil, components.fragment == nil,
              let requested = try? url().path, Self.isSameResource(components.path, as: requested),
              let items = components.queryItems,
              items.allSatisfy({ ["page", "per_page"].contains($0.name) && $0.value.flatMap(Int.init) != nil }),
              items.first(where: { $0.name == "page" })?.value.flatMap(Int.init) == current + 1
        else { return (nil, true) }
        return (current + 1, false)
    }

    /// GitHub writes repository links as `/repositories/{id}/…` for a `/repos/{owner}/{repo}/…` request.
    private static func isSameResource(_ linked: String, as requested: String) -> Bool {
        if linked == requested { return true }
        let old = requested.split(separator: "/")
        let new = linked.split(separator: "/")
        return old.first == "repos" && old.count >= 3 && new.first == "repositories" && new.count >= 2
            && Int64(new[1]) != nil && old.dropFirst(3).elementsEqual(new.dropFirst(2))
    }

    private static func base(_ remote: GitHubRemote) -> String { "/repos/\(remote.owner)/\(remote.repository)" }

    private static func paging(_ page: Int) throws -> [URLQueryItem] {
        guard (1...1000).contains(page) else { throw GitHubTransportError.invalidRequest }
        return [URLQueryItem(name: "per_page", value: String(pageSize)), URLQueryItem(name: "page", value: String(page))]
    }

    private static func isSafeComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && component.utf8.count <= 1024
            && !component.utf8.contains { $0 < 32 || $0 == 127 || $0 == UInt8(ascii: "/") }
    }

    private static func isObjectID(_ ref: String) -> Bool {
        (ref.utf8.count == 40 || ref.utf8.count == 64) && ref.allSatisfy(\.isHexDigit)
    }
}
