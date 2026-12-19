import Foundation
import GitIntelligence
import Observation

/// What the inspector reads for the selection: one commit with its files, or two commits compared.
/// Results are cached by commit (a few dozen), so going back to a commit costs no git process, and a
/// result that arrives after the selection moved on is dropped.
@MainActor
@Observable
final class IDEGitInspectorModel {
    struct CommitDetails: Equatable, Sendable {
        var commit: GitCommit
        var body: String
        var files: [GitChangedFileStat]
        var branches: [String]
    }

    struct Comparison: Equatable, Sendable {
        var older: GitCommit?
        var newer: GitCommit?
        var files: [GitChangedFile]
        var commitsOnlyInNewer: Int
    }

    enum Content: Equatable {
        case empty
        case loading
        case failed(String)
        case commit(CommitDetails)
        case comparison(Comparison)
    }

    static let cacheLimit = 32

    private(set) var content: Content = .empty
    /// The file whose diff shows under the details, by path.
    var selectedFile: String?

    @ObservationIgnored var repository: @MainActor () async -> GitRepository? = { nil }
    @ObservationIgnored var branchesProvider: @MainActor (_ hash: String) async -> [String] = { _ in [] }
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var cache: [String: CommitDetails] = [:]
    @ObservationIgnored private var cacheOrder: [String] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private(set) var loadCount = 0

    var cachedCount: Int { cache.count }

    /// Forgets what is cached (refs moved, so branch lists and decorations are stale).
    func invalidate() {
        cache = [:]
        cacheOrder = []
    }

    func showNothing() {
        generation &+= 1
        task?.cancel()
        content = .empty
        selectedFile = nil
    }

    func showCommit(_ hash: String) {
        generation &+= 1
        task?.cancel()
        selectedFile = nil
        if let hit = cache[hash] {
            content = .commit(hit)
            touch(hash)
            return
        }
        content = .loading
        let generation = generation
        let provider = repository
        let branchesProvider = branchesProvider
        task = Task { [weak self] in
            guard let repo = await provider() else {
                self?.fail("This folder is not a Git repository.", generation: generation)
                return
            }
            do {
                async let found = repo.commit(hash: hash)
                async let files = repo.commitChangesWithStats(hash: hash)
                async let branches = branchesProvider(hash)
                guard let (commit, body) = try await found else {
                    self?.fail("That commit is not in this repository.", generation: generation)
                    return
                }
                let details = CommitDetails(commit: commit, body: Self.messageBody(afterSubjectIn: body), files: try await files, branches: await branches)
                self?.finish(details, hash: hash, generation: generation)
            } catch {
                self?.fail(IDEGitSupport.describe(error), generation: generation)
            }
        }
    }

    /// `older` is the left side, so the diff reads as what happened between them.
    func showComparison(older: String, newer: String) {
        generation &+= 1
        task?.cancel()
        selectedFile = nil
        content = .loading
        let generation = generation
        let provider = repository
        task = Task { [weak self] in
            guard let repo = await provider() else {
                self?.fail("This folder is not a Git repository.", generation: generation)
                return
            }
            do {
                let result = try await repo.compare(older, newer)
                async let left = repo.commit(hash: older)
                async let right = repo.commit(hash: newer)
                let comparison = Comparison(
                    older: try await left?.commit, newer: try await right?.commit,
                    files: result.files, commitsOnlyInNewer: result.onlyInRight.count
                )
                self?.finish(comparison, generation: generation)
            } catch {
                self?.fail(IDEGitSupport.describe(error), generation: generation)
            }
        }
    }

    /// `git show %B` is the whole message, subject first; the inspector shows the subject on its own line.
    nonisolated static func messageBody(afterSubjectIn message: String) -> String {
        guard let newline = message.firstIndex(of: "\n") else { return "" }
        return String(message[message.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finish(_ details: CommitDetails, hash: String, generation: UInt64) {
        loadCount += 1
        cache[hash] = details
        touch(hash)
        while cacheOrder.count > Self.cacheLimit, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cache[oldest] = nil
        }
        guard generation == self.generation else { return }
        content = .commit(details)
    }

    private func finish(_ comparison: Comparison, generation: UInt64) {
        guard generation == self.generation else { return }
        loadCount += 1
        content = .comparison(comparison)
    }

    private func fail(_ message: String, generation: UInt64) {
        guard generation == self.generation else { return }
        content = .failed(message)
    }

    private func touch(_ hash: String) {
        cacheOrder.removeAll { $0 == hash }
        cacheOrder.append(hash)
    }
}
