import Foundation
import JavaIntelligence

/// The folders the user marked as excluded, per project, as paths relative to it. Kept on this Mac;
/// nothing is written into the project. A file that cannot be read is never written over: it is set
/// aside first, since it holds every project's marks.
@MainActor
final class IDEExcludedFolderStore {
    typealias Report = (_ title: String, _ detail: String) -> Void

    private let storeURL: URL
    private let report: Report
    private var projects: [String: Set<String>] = [:]
    private var stamp: FileChangeStamp
    private var fileIsDamaged = false
    private var saveFailed = false

    init(storeURL: URL, report: @escaping Report = IDEExcludedFolderStore.postNotification) {
        self.storeURL = storeURL
        self.report = report
        stamp = FileChangeStamp(url: storeURL)
        reload()
    }

    /// On the next turn: the store is read while views are being built.
    nonisolated static func postNotification(_ title: String, _ detail: String) {
        Task { @MainActor in
            IDEWindowRegistry.shared.workspaces.first?.notifications.post(
                title, detail: detail, category: .general, severity: .error
            )
        }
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
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileIsDamaged {
                try FileManager.default.moveItem(at: storeURL, to: unusedCopyURL())
                fileIsDamaged = false
            }
            try JSONEncoder().encode(projects).write(to: storeURL, options: .atomic)
            saveFailed = false
        } catch {
            if !saveFailed {
                report("Excluded Folders Not Saved",
                       "Your exclusions apply until Umbra quits. \(error.localizedDescription)")
            }
            saveFailed = true
        }
        stamp.update(at: storeURL)
    }

    private func unusedCopyURL() -> URL {
        let folder = storeURL.deletingLastPathComponent()
        let name = storeURL.deletingPathExtension().lastPathComponent + ".damaged"
        var copy = folder.appendingPathComponent(name + ".json")
        var number = 2
        while FileManager.default.fileExists(atPath: copy.path) {
            copy = folder.appendingPathComponent("\(name)-\(number).json")
            number += 1
        }
        return copy
    }

    private func reloadIfChangedOnDisk() {
        guard stamp.hasChanged(at: storeURL) else { return }
        reload()
        stamp.update(at: storeURL)
    }

    /// A damaged file leaves what is in memory as it was.
    private func reload() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            projects = [:]
            fileIsDamaged = false
            return
        }
        do {
            projects = try JSONDecoder().decode([String: Set<String>].self, from: Data(contentsOf: storeURL))
            fileIsDamaged = false
        } catch {
            if !fileIsDamaged {
                report("Excluded Folders Could Not Be Read",
                       "\(storeURL.path) is damaged. A copy is kept beside it before Umbra writes the file again.")
            }
            fileIsDamaged = true
        }
    }
}
