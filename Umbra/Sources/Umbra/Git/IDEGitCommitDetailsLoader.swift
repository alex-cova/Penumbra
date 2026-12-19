import Foundation
import GitIntelligence

/// What a selected commit shows: its patch (or one file's patch), the files it changed, and the
/// branches that contain it. Commits never change, so the first two are kept in a small bounded cache
/// keyed by repository, commit and file filter, and selecting a commit again costs no git process.
/// The containing branches do change with refs, so they are cached only until `invalidateBranches()`
/// (called whenever refs may have moved).
///
/// Shared by the History tab's selection (`IDEGitStatusModel.selectCommit`) and the Git workspace's
/// inspector. Thread-safe; a failed read is never cached.
final class IDEGitCommitDetailsLoader: @unchecked Sendable {
    struct Details: Sendable, Equatable {
        var text: String
        var files: [GitChangedFile]
    }

    private struct Key: Hashable {
        var root: String
        var hash: String
        var filePath: String?
    }

    static let failureText = "Could not load commit."

    private let capacity: Int
    private let lock = NSLock()
    private var details: [Key: Details] = [:]
    /// Least recently used first.
    private var order: [Key] = []
    private var branches: [Key: [String]] = [:]
    private var branchGeneration: UInt64 = 0

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    var cachedCount: Int { lock.withLock { details.count } }

    /// The cached details, without touching git. Nil when `hash` has not been read (or was evicted).
    func cached(root: URL, hash: String, filePath: String?) -> Details? {
        let key = Key(root: root.path, hash: hash, filePath: filePath)
        return lock.withLock {
            guard let value = details[key] else { return nil }
            touch(key)
            return value
        }
    }

    func details(root: URL, existing: GitRepository?, hash: String, filePath: String?) async -> Details {
        if let hit = cached(root: root, hash: hash, filePath: filePath) { return hit }
        let key = Key(root: root.path, hash: hash, filePath: filePath)
        guard let repo = try? await IDEGitSupport.repository(for: root, existing: existing) else {
            return Details(text: Self.failureText, files: [])
        }
        var text: String?
        if let filePath, let diff = try? await repo.commitDiff(hash: hash, path: filePath), !diff.isEmpty {
            text = diff
        } else {
            text = try? await repo.show(hash: hash)
        }
        let files = try? await repo.commitChanges(hash: hash)
        let value = Details(text: text ?? Self.failureText, files: files ?? [])
        // A cancelled or failed read would otherwise be remembered as the commit's content.
        if text != nil, files != nil, !Task.isCancelled { store(value, for: key) }
        return value
    }

    /// The branches that contain `hash`, cached until refs move.
    func branches(root: URL, existing: GitRepository?, hash: String) async -> [String] {
        let key = Key(root: root.path, hash: hash, filePath: nil)
        let generation = lock.withLock { () -> UInt64 in branchGeneration }
        if let hit = lock.withLock({ branches[key] }) { return hit }
        guard let repo = try? await IDEGitSupport.repository(for: root, existing: existing) else { return [] }
        let found = await repo.branchesContaining(hash)
        lock.withLock {
            // Refs moved while git ran: the answer may already be stale, so it is not kept.
            if generation == branchGeneration, !Task.isCancelled { branches[key] = found }
        }
        return found
    }

    func invalidateBranches() {
        lock.withLock {
            branchGeneration &+= 1
            branches.removeAll()
        }
    }

    func removeAll() {
        lock.withLock {
            details.removeAll()
            order.removeAll()
            branches.removeAll()
            branchGeneration &+= 1
        }
    }

    // MARK: - Cache

    private func store(_ value: Details, for key: Key) {
        lock.withLock {
            details[key] = value
            touch(key)
            while order.count > capacity {
                details[order.removeFirst()] = nil
            }
        }
    }

    /// Callers hold the lock.
    private func touch(_ key: Key) {
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
    }
}
