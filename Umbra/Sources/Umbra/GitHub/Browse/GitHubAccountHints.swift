import Foundation

/// Which account a repository was cloned with, so the new window starts on it. Holds numeric
/// user IDs and repository names, never credentials.
struct GitHubAccountHints {
    static let defaultsKey = "umbra.github.accountHints"
    private static let limit = 100

    var defaults: UserDefaults = .standard

    func account(for remote: GitHubRemote) -> Int64? {
        entries.first { $0.hasPrefix(prefix(remote)) }.flatMap { Int64($0.dropFirst(prefix(remote).count)) }
    }

    func remember(_ userID: Int64, for remote: GitHubRemote) {
        let others = entries.filter { !$0.hasPrefix(prefix(remote)) }
        defaults.set(Array(([prefix(remote) + String(userID)] + others).prefix(Self.limit)), forKey: Self.defaultsKey)
    }

    private var entries: [String] { defaults.stringArray(forKey: Self.defaultsKey) ?? [] }

    private func prefix(_ remote: GitHubRemote) -> String { "\(remote.owner)/\(remote.repository)=" }
}
