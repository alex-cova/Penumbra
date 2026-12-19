import Foundation

public enum GitSubmoduleState: Sendable, Equatable {
    /// Not cloned yet (`-`).
    case uninitialized
    /// Checked out at the commit the repository records.
    case upToDate
    /// Checked out at another commit than the one recorded (`+`).
    case modified
    /// Merge conflicts in it (`U`).
    case conflicted
}

public struct GitSubmodule: Sendable, Equatable, Identifiable {
    public let path: String
    public let name: String
    public let url: String?
    /// The commit it is checked out at, or the one recorded when it is not cloned.
    public let hash: String
    public let state: GitSubmoduleState
    /// `heads/main`, `v1.2-3-gabcdef`: what `git describe` says, when it has a checkout.
    public let describe: String?

    public var id: String { path }

    public init(path: String, name: String, url: String?, hash: String, state: GitSubmoduleState, describe: String?) {
        self.path = path
        self.name = name
        self.url = url
        self.hash = hash
        self.state = state
        self.describe = describe
    }
}

public enum GitSubmoduleParser {
    /// `git submodule status`: `<state><sha> <path> (<describe>)`, the state a space, `-`, `+` or `U`.
    public static func parseStatus(_ text: String) -> [(path: String, hash: String, state: GitSubmoduleState, describe: String?)] {
        text.split(separator: "\n").compactMap { rawLine in
            let line = String(rawLine)
            guard let marker = line.first else { return nil }
            let state: GitSubmoduleState
            switch marker {
            case "-": state = .uninitialized
            case "+": state = .modified
            case "U": state = .conflicted
            default: state = .upToDate
            }
            let rest = line.dropFirst()
            guard let space = rest.firstIndex(of: " ") else { return nil }
            let hash = String(rest[..<space])
            var path = String(rest[rest.index(after: space)...])
            var describe: String?
            if path.hasSuffix(")"), let open = path.range(of: " (", options: .backwards) {
                describe = String(path[open.upperBound...].dropLast())
                path = String(path[..<open.lowerBound])
            }
            return (path, hash, state, describe)
        }
    }

    /// `.gitmodules` as `git config -z --get-regexp` prints it: `submodule.<name>.<key>\n<value>\0`.
    public static func parseModules(_ data: String) -> [(name: String, path: String, url: String?)] {
        var paths: [String: String] = [:]
        var urls: [String: String] = [:]
        for record in data.split(separator: "\0") {
            guard let newline = record.firstIndex(of: "\n") else { continue }
            let key = String(record[..<newline])
            let value = String(record[record.index(after: newline)...])
            guard key.hasPrefix("submodule.") else { continue }
            let rest = key.dropFirst("submodule.".count)
            if rest.hasSuffix(".path") { paths[String(rest.dropLast(".path".count))] = value }
            if rest.hasSuffix(".url") { urls[String(rest.dropLast(".url".count))] = value }
        }
        return paths.map { (name: $0.key, path: $0.value, url: urls[$0.key]) }.sorted { $0.path < $1.path }
    }
}

extension GitRepository {
    /// The repository's submodules (one level), from `.gitmodules` and `git submodule status`.
    public func submodules() async throws -> [GitSubmodule] {
        let modules = (try? await readOnly(["config", "--file", ".gitmodules", "-z", "--get-regexp", "^submodule\\."]))
            .map { GitSubmoduleParser.parseModules($0.text) } ?? []
        guard !modules.isEmpty else { return [] }
        let status = GitSubmoduleParser.parseStatus(try await readOnly(["submodule", "status"]).text)
        return modules.map { module in
            let found = status.first { $0.path == module.path }
            return GitSubmodule(
                path: module.path, name: module.name, url: module.url, hash: found?.hash ?? "",
                state: found?.state ?? .uninitialized, describe: found?.describe)
        }
    }

    private func validated(_ paths: [String]) throws -> [String] {
        for path in paths where path.isEmpty || path.hasPrefix("-") {
            throw GitError.invalidRequest("Enter a valid submodule path.")
        }
        return paths
    }

    /// `submodule init`: copies the URLs from `.gitmodules` into the local config. Nothing is fetched.
    public func submoduleInit(paths: [String] = []) async throws {
        _ = try await mutate(["submodule", "init", "--"] + (try validated(paths)))
    }

    /// `submodule update`: checks each out at the recorded commit, cloning those not cloned yet when
    /// `initialize` is set. Reaches the network.
    public func submoduleUpdate(paths: [String] = [], initialize: Bool = true, recursive: Bool = true) async throws {
        var args = ["submodule", "update"]
        if initialize { args.append("--init") }
        if recursive { args.append("--recursive") }
        args.append("--")
        _ = try await mutate(args + (try validated(paths)), network: true)
    }

    /// `submodule sync`: copies the URLs in `.gitmodules` into each submodule's own config.
    public func submoduleSync(paths: [String] = [], recursive: Bool = true) async throws {
        var args = ["submodule", "sync"]
        if recursive { args.append("--recursive") }
        args.append("--")
        _ = try await mutate(args + (try validated(paths)))
    }
}
