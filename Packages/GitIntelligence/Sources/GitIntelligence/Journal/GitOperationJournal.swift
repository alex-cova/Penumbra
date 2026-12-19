import Foundation

/// The persistent list of operations for one repository, kept in the repository's common git directory
/// (`umbra/operation-journal.json`) so every worktree of it sees the same history. A damaged file is set
/// aside rather than overwritten.
public actor GitOperationJournal {
    public static let maximumRecords = 200

    private let file: URL
    private var loaded: [GitOperationRecord]?

    nonisolated(unsafe) private static var shared: [String: GitOperationJournal] = [:]
    private static let lock = NSLock()

    /// One journal per directory, so two callers never write the same file from different actors.
    public static func journal(in directory: URL) -> GitOperationJournal {
        lock.lock()
        defer { lock.unlock() }
        let key = directory.standardizedFileURL.path
        if let existing = shared[key] { return existing }
        let made = GitOperationJournal(directory: directory)
        shared[key] = made
        return made
    }

    init(directory: URL) {
        file = directory.appendingPathComponent("operation-journal.json")
    }

    /// Newest first.
    public func records() -> [GitOperationRecord] {
        load().sorted { $0.date > $1.date }
    }

    /// Adds a record; the oldest beyond `maximumRecords` fall out and are returned (their recovery
    /// references should be removed).
    @discardableResult
    public func append(_ record: GitOperationRecord) -> [GitOperationRecord] {
        var all = load()
        all.append(record)
        all.sort { $0.date > $1.date }
        let dropped = all.count > Self.maximumRecords ? Array(all[Self.maximumRecords...]) : []
        all = Array(all.prefix(Self.maximumRecords))
        save(all)
        return dropped
    }

    public func markUndone(_ id: UUID, at date: Date = Date()) {
        var all = load()
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].undoneAt = date
        save(all)
    }

    /// Records whose recovery references have expired; they keep their line but lose the references.
    public func expireRecovery(now: Date = Date()) -> [GitOperationRecord] {
        var all = load()
        var expired: [GitOperationRecord] = []
        for index in all.indices where all[index].expiry <= now && !all[index].recoveryRefs.isEmpty {
            expired.append(all[index])
            all[index].recoveryRefs = []
        }
        if !expired.isEmpty { save(all) }
        return expired
    }

    // MARK: Storage

    private func load() -> [GitOperationRecord] {
        if let loaded { return loaded }
        var records: [GitOperationRecord] = []
        if let data = try? Data(contentsOf: file) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            if let decoded = try? decoder.decode([GitOperationRecord].self, from: data) {
                records = decoded
            } else {
                // Not ours to destroy: keep the damaged file next to it.
                let aside = file.deletingLastPathComponent().appendingPathComponent("operation-journal.damaged.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: file, to: aside)
            }
        }
        loaded = records
        return records
    }

    private func save(_ records: [GitOperationRecord]) {
        loaded = records
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(records) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
