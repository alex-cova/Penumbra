import Foundation

/// The local branches and HEAD of a repository at one moment: what an operation is compared against.
public struct GitRefSnapshot: Sendable, Equatable, Codable {
    /// The commit HEAD names, nil on an unborn branch.
    public var head: String?
    /// The branch HEAD is on, nil when detached.
    public var headBranch: String?
    /// Short branch name to commit.
    public var branches: [String: String]

    public init(head: String? = nil, headBranch: String? = nil, branches: [String: String] = [:]) {
        self.head = head
        self.headBranch = headBranch
        self.branches = branches
    }
}

/// One operation Umbra ran that moved a branch or HEAD, with what is needed to take it back.
public struct GitOperationRecord: Sendable, Equatable, Codable, Identifiable {
    public struct BranchChange: Sendable, Equatable, Codable {
        public let name: String
        /// Nil when the operation created the branch.
        public let before: String?
        /// Nil when the operation deleted the branch.
        public let after: String?

        public init(name: String, before: String?, after: String?) {
            self.name = name
            self.before = before
            self.after = after
        }
    }

    public let id: UUID
    public let date: Date
    public let title: String
    public let branchChanges: [BranchChange]
    public let headBefore: String?
    public let headAfter: String?
    public let headBranchBefore: String?
    public let headBranchAfter: String?
    /// `refs/umbra/recovery/<id>/<n>`: they keep the commits the operation left behind from being collected.
    public var recoveryRefs: [String]
    /// After this the recovery references are removed.
    public var expiry: Date
    public var undoneAt: Date?
    /// Whether recovery references were meant to be written. Nil in records from before the choice existed.
    public let backupKept: Bool?

    public var isBackedUp: Bool { backupKept ?? true }

    public init(
        id: UUID = UUID(), date: Date, title: String, branchChanges: [BranchChange],
        headBefore: String?, headAfter: String?, headBranchBefore: String?, headBranchAfter: String?,
        recoveryRefs: [String] = [], expiry: Date, undoneAt: Date? = nil, backupKept: Bool? = true
    ) {
        self.id = id
        self.date = date
        self.title = title
        self.branchChanges = branchChanges
        self.headBefore = headBefore
        self.headAfter = headAfter
        self.headBranchBefore = headBranchBefore
        self.headBranchAfter = headBranchAfter
        self.recoveryRefs = recoveryRefs
        self.expiry = expiry
        self.undoneAt = undoneAt
        self.backupKept = backupKept
    }

    /// What the operation changed, or nil when branches and HEAD ended up where they started. A nil
    /// `retention` records it without a backup reference.
    public static func make(
        title: String, before: GitRefSnapshot, after: GitRefSnapshot, date: Date = Date(), retention: TimeInterval?
    ) -> GitOperationRecord? {
        var changes: [BranchChange] = []
        for name in Set(before.branches.keys).union(after.branches.keys).sorted() {
            let old = before.branches[name], new = after.branches[name]
            if old != new { changes.append(BranchChange(name: name, before: old, after: new)) }
        }
        guard !changes.isEmpty || before.head != after.head else { return nil }
        return GitOperationRecord(
            date: date, title: title, branchChanges: changes,
            headBefore: before.head, headAfter: after.head,
            headBranchBefore: before.headBranch, headBranchAfter: after.headBranch,
            expiry: date.addingTimeInterval(retention ?? 0), backupKept: retention != nil)
    }

    /// The commit to offer as a recovery point: the first branch's old tip, else HEAD's.
    public var recoveryPoint: String? {
        branchChanges.compactMap(\.before).first ?? headBefore
    }

    /// Every distinct commit the operation left behind.
    var commitsToKeep: [String] {
        var seen = Set<String>()
        return (branchChanges.compactMap(\.before) + [headBefore].compactMap { $0 }).filter { seen.insert($0).inserted }
    }
}

/// Whether a record can be taken back now, and what it would do.
public struct GitUndoAssessment: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        /// `reset --keep` of the checked-out branch (or detached HEAD).
        case resetCurrent(to: String)
        case moveBranch(name: String, from: String, to: String)
        case createBranch(name: String, at: String)
        case deleteBranch(name: String, expecting: String)
    }

    public var steps: [Step]
    /// Why it cannot be undone; empty when it can.
    public var blockers: [String]
    /// What to know before undoing (the result is already on a remote).
    public var warnings: [String]

    public var isAvailable: Bool { blockers.isEmpty && !steps.isEmpty }

    public init(steps: [Step], blockers: [String], warnings: [String]) {
        self.steps = steps
        self.blockers = blockers
        self.warnings = warnings
    }
}

/// One line of a reflog.
public struct GitReflogEntry: Sendable, Equatable, Identifiable {
    /// Position, newest first: `HEAD@{index}`.
    public let index: Int
    public let hash: String
    public let date: Date
    /// What git recorded: `commit: message`, `checkout: moving from a to b`, `rebase (pick): …`.
    public let message: String
    /// The commit's own subject.
    public let subject: String

    public var id: Int { index }
    public var shortHash: String { String(hash.prefix(7)) }

    public init(index: Int, hash: String, date: Date, message: String, subject: String) {
        self.index = index
        self.hash = hash
        self.date = date
        self.message = message
        self.subject = subject
    }
}
