import Foundation

/// One repository in the switcher.
struct IDEGitRepositoryEntry: Identifiable, Equatable {
    let url: URL
    var isCurrent = false
    var isFavorite = false
    var id: String { url.standardizedFileURL.path }
    var name: String { url.lastPathComponent }
    /// The parent folder, to tell two checkouts with the same name apart.
    var location: String { url.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
}

/// The repositories the switcher lists: the ones open in windows, the favorites, then recent projects.
/// A repository appears once, in the first group that has it. Pure.
enum IDEGitRepositoryDirectory {
    struct Sections: Equatable {
        var open: [IDEGitRepositoryEntry] = []
        var favorites: [IDEGitRepositoryEntry] = []
        var recents: [IDEGitRepositoryEntry] = []
        var isEmpty: Bool { open.isEmpty && favorites.isEmpty && recents.isEmpty }
    }

    static let recentLimit = 8

    static func sections(
        openRoots: [URL], favorites: [URL], recents: [URL], current: URL?, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> Sections {
        let favoritePaths = Set(favorites.map { $0.standardizedFileURL.path })
        let currentPath = current?.standardizedFileURL.path
        var seen = Set<String>()
        func entries(_ urls: [URL], limit: Int = .max, requiresFolder: Bool) -> [IDEGitRepositoryEntry] {
            var result: [IDEGitRepositoryEntry] = []
            for url in urls {
                let path = url.standardizedFileURL.path
                guard !seen.contains(path), !requiresFolder || exists(url) else { continue }
                seen.insert(path)
                result.append(IDEGitRepositoryEntry(url: url.standardizedFileURL, isCurrent: path == currentPath, isFavorite: favoritePaths.contains(path)))
                if result.count == limit { break }
            }
            return result
        }
        // An open window's folder is listed even if it just vanished: it is still a window.
        let open = entries(openRoots, requiresFolder: false)
        return Sections(
            open: open,
            favorites: entries(favorites, requiresFolder: true),
            recents: entries(recents, limit: recentLimit, requiresFolder: true))
    }
}

/// Repositories the user starred, kept in `UserDefaults` in the order they were added.
enum IDEGitFavoriteRepositories {
    static let key = "umbra.git.favoriteRepositories"

    static func all(defaults: UserDefaults = .standard) -> [URL] {
        (defaults.stringArray(forKey: key) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static func contains(_ url: URL, defaults: UserDefaults = .standard) -> Bool {
        let path = url.standardizedFileURL.path
        return (defaults.stringArray(forKey: key) ?? []).contains(path)
    }

    /// Adds `url`, or removes it when it is there. Returns whether it is a favorite afterwards.
    @discardableResult
    static func toggle(_ url: URL, defaults: UserDefaults = .standard) -> Bool {
        let path = url.standardizedFileURL.path
        var paths = defaults.stringArray(forKey: key) ?? []
        if let index = paths.firstIndex(of: path) {
            paths.remove(at: index)
            defaults.set(paths, forKey: key)
            return false
        }
        paths.append(path)
        defaults.set(paths, forKey: key)
        return true
    }
}
