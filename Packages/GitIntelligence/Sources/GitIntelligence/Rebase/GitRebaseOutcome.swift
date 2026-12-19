import Foundation

/// What a rebase plan leaves behind: the commits that will exist afterwards, oldest first, and the
/// ones that are gone. Pure, so a sheet can show the before and the after while the plan is edited.
public struct GitRebaseOutcome: Sendable, Equatable {
    public struct Commit: Sendable, Equatable, Identifiable {
        public var id: String { sources.first ?? subject }
        /// The first line of the commit's message afterwards.
        public var subject: String
        /// The original commits this one is made of, oldest first: one, or several when squashed.
        public var sources: [String]
        public var isReworded: Bool
        /// The rebase stops here so the commit can be amended.
        public var pausesForEdit: Bool
        public var isCombined: Bool { sources.count > 1 }
    }

    public var commits: [Commit]
    public var dropped: [GitRebaseStep]
    /// Commits that keep their message and content but are replayed (all of them, after the first change).
    public var replayedCount: Int { commits.count }
}

extension GitRebasePlan {
    public func outcome() -> GitRebaseOutcome {
        var commits: [GitRebaseOutcome.Commit] = []
        var dropped: [GitRebaseStep] = []
        for step in steps {
            switch step.action {
            case .drop:
                dropped.append(step)
            case .pick, .reword, .edit:
                let message = step.message?.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)
                commits.append(GitRebaseOutcome.Commit(
                    subject: step.action == .reword ? (message ?? step.subject) : step.subject,
                    sources: [step.hash], isReworded: step.action == .reword, pausesForEdit: step.action == .edit))
            case .squash, .fixup:
                if var last = commits.popLast() {
                    last.sources.append(step.hash)
                    commits.append(last)
                } else {
                    // Nothing above to meld into: validation refuses this plan; show it as a plain commit.
                    commits.append(GitRebaseOutcome.Commit(subject: step.subject, sources: [step.hash], isReworded: false, pausesForEdit: false))
                }
            }
        }
        // A group's final message, given on its head step, names the combined commit.
        var headIndex = -1
        var index = 0
        var groups: [(head: GitRebaseStep, count: Int)] = []
        for step in steps where step.action != .drop {
            if step.action == .squash || step.action == .fixup {
                if !groups.isEmpty { groups[groups.count - 1].count += 1 }
            } else {
                groups.append((step, 1))
            }
        }
        for group in groups {
            headIndex += 1
            index = headIndex
            guard commits.indices.contains(index), commits[index].isCombined, group.head.action != .reword,
                  let message = group.head.message?.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)
            else { continue }
            commits[index].subject = message
        }
        return GitRebaseOutcome(commits: commits, dropped: dropped)
    }
}
