import Foundation

/// An entry of Open Recent and what it is called: its name, and the folder it is in when another entry has
/// the same name ("app — client", "app — server"), so two checkouts can be told apart.
struct IDERecentTitle: Identifiable {
    let url: URL
    let title: String

    var id: String { url.path }

    static func entries(for urls: [URL]) -> [Self] {
        zip(urls, titles(for: urls)).map { Self(url: $0, title: $1) }
    }

    static func titles(for urls: [URL]) -> [String] {
        let names = Dictionary(grouping: urls, by: \.lastPathComponent)
        return urls.map { url in
            let name = url.lastPathComponent
            guard let twins = names[name], twins.count > 1 else {
                return name
            }
            return "\(name) — \(folder(of: url, amongst: twins))"
        }
    }

    /// The shortest tail of the parent path that no other entry shares.
    private static func folder(of url: URL, amongst twins: [URL]) -> String {
        let own = Array(url.deletingLastPathComponent().pathComponents.drop { $0 == "/" })
        let others = twins.filter { $0.path != url.path }.map { twin in
            Array(twin.deletingLastPathComponent().pathComponents.drop { $0 == "/" })
        }
        guard !own.isEmpty else {
            return "/"
        }
        for length in 1...own.count {
            let tail = own.suffix(length)
            if !others.contains(where: { $0.suffix(length).elementsEqual(tail) }) {
                return tail.joined(separator: "/")
            }
        }
        return "/" + own.joined(separator: "/")
    }
}
