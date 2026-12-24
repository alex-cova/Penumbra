import Foundation

/// The summary of each conversation file already read, valid while the file on disk is the same one.
/// Another window or the command line may write the same folder, so the file's identity is checked on
/// every lookup rather than trusted.
final class SessionSummaryCache: @unchecked Sendable {
    /// Every save replaces the file, so its number changes even when the size and the time do not.
    private struct Stamp: Equatable {
        let modified: Date
        let size: Int
        let number: Int

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? Int,
                  let number = attributes[.systemFileNumber] as? Int
            else { return nil }
            self.modified = modified
            self.size = size
            self.number = number
        }
    }

    private let lock = NSLock()
    /// By path. A summary is a few strings, one per conversation the user keeps.
    private var entries: [String: (stamp: Stamp, summary: SessionSummary)] = [:]

    /// The summary of the file at `url`: the one kept for it, else what `read` finds.
    func summary(for url: URL, read: () -> SessionSummary?) -> SessionSummary? {
        // Taken before the read: a file replaced meanwhile then no longer matches and is read again.
        let stamp = Stamp(url)
        if let stamp, let entry = lock.withLock({ entries[url.path] }), entry.stamp == stamp {
            return entry.summary
        }
        let summary = read()
        lock.withLock { entries[url.path] = stamp.flatMap { stamp in summary.map { (stamp, $0) } } }
        return summary
    }

    /// Records what was just written to `url`, or forgets a file that is gone.
    func set(_ summary: SessionSummary?, for url: URL) {
        let stamp = summary == nil ? nil : Stamp(url)
        lock.withLock { entries[url.path] = stamp.flatMap { stamp in summary.map { (stamp, $0) } } }
    }
}
