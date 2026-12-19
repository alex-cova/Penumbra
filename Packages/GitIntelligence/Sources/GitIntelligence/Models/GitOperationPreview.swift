import Foundation

/// What a merge, rebase, cherry-pick or branch move would do, read before anything is changed. The
/// two hashes are what the names meant when the preview was made: the host passes them back to the
/// operation, which refuses when either name has moved since.
public struct GitOperationPreview: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case merge
        case rebase
        case cherryPick
        case moveBranch
    }

    public var kind: Kind
    public var sourceName: String
    public var destinationName: String
    public var sourceHash: String
    public var destinationHash: String
    /// The commits the operation applies, replays or adds, newest first (at most `commitLimit`).
    public var commits: [GitCommit]
    public var commitCount: Int
    /// A branch move that rewinds: the commits the branch would leave behind, newest first.
    public var droppedCommits: [GitCommit]
    public var droppedCount: Int
    public var isFastForward: Bool
    /// There is nothing to do (the source is already in the destination, or the branch is already there).
    public var isUpToDate: Bool
    /// Files that would conflict; nil when git could not say (an older git, a root commit…).
    public var conflictedFiles: [String]?
    /// A rebase replays one commit after another, so the tips' merge is an indication, not a promise.
    public var conflictsAreApproximate: Bool
    /// Remote branches that already hold commits this operation rewrites or drops: a force push follows.
    public var publishedOn: [String]
    public var notes: [String]

    public static let commitLimit = 200

    public init(
        kind: Kind, sourceName: String, destinationName: String, sourceHash: String, destinationHash: String,
        commits: [GitCommit] = [], commitCount: Int = 0, droppedCommits: [GitCommit] = [], droppedCount: Int = 0,
        isFastForward: Bool = false, isUpToDate: Bool = false, conflictedFiles: [String]? = nil,
        conflictsAreApproximate: Bool = false, publishedOn: [String] = [], notes: [String] = []
    ) {
        self.kind = kind
        self.sourceName = sourceName
        self.destinationName = destinationName
        self.sourceHash = sourceHash
        self.destinationHash = destinationHash
        self.commits = commits
        self.commitCount = commitCount
        self.droppedCommits = droppedCommits
        self.droppedCount = droppedCount
        self.isFastForward = isFastForward
        self.isUpToDate = isUpToDate
        self.conflictedFiles = conflictedFiles
        self.conflictsAreApproximate = conflictsAreApproximate
        self.publishedOn = publishedOn
        self.notes = notes
    }
}
