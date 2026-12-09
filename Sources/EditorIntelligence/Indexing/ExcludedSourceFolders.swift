import Foundation

/// Folders a host asked the indexes to leave out. Every project walk that feeds an index or a batch
/// inspection asks here, so one list covers them without each provider carrying it. Empty unless the
/// host sets it.
///
/// Kept per owner (a project folder), so setting one project's list leaves the others'. A folder is
/// matched under the spelling given and under its resolved one, because walkers report either.
public final class ExcludedSourceFolders: @unchecked Sendable {
    public static let shared = ExcludedSourceFolders()

    private let lock = NSLock()
    private var byOwner: [String: Set<String>] = [:]
    private var all: Set<String> = []

    public init() {}

    public func set(_ folders: Set<String>, owner: String) {
        var spellings = folders
        for folder in folders {
            if let resolved = realpath(folder, nil) {
                spellings.insert(String(cString: resolved))
                free(resolved)
            }
            spellings.insert(URL(fileURLWithPath: folder).standardizedFileURL.path)
        }
        lock.lock()
        defer { lock.unlock() }
        byOwner[owner] = spellings.isEmpty ? nil : spellings
        all = byOwner.values.reduce(into: []) { $0.formUnion($1) }
    }

    /// Whether `path` is an excluded folder or is inside one.
    public func contains(_ path: String) -> Bool {
        let folders = snapshot()
        guard !folders.isEmpty else { return false }
        return folders.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// A number that changes when what is excluded inside `directory` changes, and is 0 when nothing is.
    /// Stable across launches, for the stamp of a stored index.
    public func fingerprint(under directory: String) -> Int64 {
        let folders = snapshot()
        guard !folders.isEmpty else { return 0 }
        let inside = folders.filter { $0 == directory || $0.hasPrefix(directory + "/") || directory.hasPrefix($0 + "/") }
        guard !inside.isEmpty else { return 0 }
        // FNV-1a: `hashValue` differs from one launch to the next.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in inside.sorted().joined(separator: "\n").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        return Int64(bitPattern: hash >> 1)
    }

    private func snapshot() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return all
    }
}
