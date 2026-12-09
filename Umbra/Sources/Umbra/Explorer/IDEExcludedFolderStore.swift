import Foundation
import JavaIntelligence

/// The folders the user marked as excluded, per project, as paths relative to it. Kept on this Mac;
/// nothing is written into the project.
@MainActor
final class IDEExcludedFolderStore {
    private let storeURL: URL
    private var projects: [String: Set<String>]
    private var stamp: FileChangeStamp

    init(storeURL: URL) {
        self.storeURL = storeURL
        projects = Self.load(storeURL) ?? [:]
        stamp = FileChangeStamp(url: storeURL)
    }

    static var defaultStoreURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("excluded-folders.json")
    }

    func folders(project root: URL) -> Set<String> {
        reloadIfChangedOnDisk()
        return projects[root.path] ?? []
    }

    /// The project folder itself and anything outside it are ignored.
    func setExcluded(_ excluded: Bool, folder: URL, project root: URL) {
        guard let relative = Self.relativePath(of: folder, in: root) else { return }
        update(root) { folders in
            if excluded { folders.insert(relative) } else { folders.remove(relative) }
        }
    }

    /// Keeps the mark on a folder that was renamed or moved inside the project, and on those under it.
    func didMove(from old: URL, to new: URL, project root: URL) {
        guard let from = Self.relativePath(of: old, in: root), let to = Self.relativePath(of: new, in: root) else { return }
        update(root) { folders in
            folders = Set(folders.map { path in
                if path == from { return to }
                return path.hasPrefix(from + "/") ? to + path.dropFirst(from.count) : path
            })
        }
    }

    /// Compared as spelled: the Explorer's paths are built from the root's own spelling, and
    /// `standardizedFileURL` would respell only the ones that exist (`/private/var` and `/var`).
    static func relativePath(of folder: URL, in root: URL) -> String? {
        let rootPath = root.path + "/"
        let path = folder.path
        guard path.hasPrefix(rootPath), path.count > rootPath.count else { return nil }
        return String(path.dropFirst(rootPath.count))
    }

    private func update(_ root: URL, _ change: (inout Set<String>) -> Void) {
        reloadIfChangedOnDisk()
        let key = root.path
        var folders = projects[key] ?? []
        change(&folders)
        guard folders != projects[key] ?? [] else { return }
        projects[key] = folders.isEmpty ? nil : folders
        guard let data = try? JSONEncoder().encode(projects) else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: storeURL, options: .atomic)
        stamp.update(at: storeURL)
    }

    private func reloadIfChangedOnDisk() {
        guard stamp.hasChanged(at: storeURL) else { return }
        projects = Self.load(storeURL) ?? [:]
        stamp.update(at: storeURL)
    }

    private static func load(_ url: URL) -> [String: Set<String>]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([String: Set<String>].self, from: data)
    }
}
