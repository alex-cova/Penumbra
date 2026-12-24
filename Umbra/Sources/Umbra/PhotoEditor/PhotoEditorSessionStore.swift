import Foundation

/// Autosaved edit recipes for the photo editor, ported from the reference
/// `PhotoEditorSessionStore`. Umbra keeps one JSON file keyed by file path (the reference kept a
/// single snapshot for its single open photo; Umbra edits many tabs). Security-scoped bookmark
/// handling is unchanged: files opened from outside the project sandbox need the bookmark to
/// re-resolve on restore.
struct PhotoEditorSessionStore {
    struct Snapshot: Codable, Sendable {
        var bookmark: Data
        var adjustments: EditAdjustment
    }

    static var fileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("PhotoEditor", isDirectory: true)
            .appendingPathComponent("sessions.json")
    }

    static func save(_ snapshot: Snapshot, forPath path: String, fileURL: URL = fileURL) {
        var snapshots = loadAll(fileURL: fileURL)
        snapshots[path] = snapshot
        persist(snapshots, fileURL: fileURL)
    }

    static func load(forPath path: String, fileURL: URL = fileURL) -> Snapshot? {
        loadAll(fileURL: fileURL)[path]
    }

    static func clear(forPath path: String, fileURL: URL = fileURL) {
        var snapshots = loadAll(fileURL: fileURL)
        snapshots.removeValue(forKey: path)
        persist(snapshots, fileURL: fileURL)
    }

    private static func loadAll(fileURL: URL) -> [String: Snapshot] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Snapshot].self, from: data)) ?? [:]
    }

    private static func persist(_ snapshots: [String: Snapshot], fileURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshots)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Best-effort autosave; a failed write must never interrupt editing.
        }
    }

    static func makeBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }
}
