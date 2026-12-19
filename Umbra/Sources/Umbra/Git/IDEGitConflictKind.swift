import Foundation

/// What kind of conflict a file is in, from git's two status letters, and the explicit choices that
/// make sense for it: a file one side deleted is "keep it or delete it", not a text merge.
enum IDEGitConflictKind: Equatable, Sendable {
    case bothModified
    case bothAdded
    /// `DU`: this side deleted it, the other changed it.
    case deletedByUs
    /// `UD`: the other side deleted it, this side changed it.
    case deletedByThem
    /// `AU`: only this side added it.
    case addedByUs
    /// `UA`: only the other side added it.
    case addedByThem
    case bothDeleted

    init(indexCode: Character, worktreeCode: Character) {
        switch (indexCode, worktreeCode) {
        case ("A", "A"): self = .bothAdded
        case ("D", "U"): self = .deletedByUs
        case ("U", "D"): self = .deletedByThem
        case ("A", "U"): self = .addedByUs
        case ("U", "A"): self = .addedByThem
        case ("D", "D"): self = .bothDeleted
        default: self = .bothModified
        }
    }

    /// A text three-way merge only makes sense when both sides have the file.
    var canMerge: Bool { self == .bothModified || self == .bothAdded }

    /// One line under the file name; nil for the ordinary case.
    var summary: String? {
        switch self {
        case .bothModified: nil
        case .bothAdded: "added on both sides"
        case .deletedByUs: "deleted by you, changed by them"
        case .deletedByThem: "changed by you, deleted by them"
        case .addedByUs: "added by you"
        case .addedByThem: "added by them"
        case .bothDeleted: "deleted on both sides"
        }
    }

    /// What taking your side (stage 2) does, in words.
    var yoursLabel: String {
        switch self {
        case .bothModified: "Accept Yours"
        case .bothAdded: "Keep Yours"
        case .deletedByUs, .addedByThem, .bothDeleted: "Delete File"
        case .deletedByThem: "Keep Your Version"
        case .addedByUs: "Keep Added File"
        }
    }

    /// What taking their side (stage 3) does, in words.
    var theirsLabel: String {
        switch self {
        case .bothModified: "Accept Theirs"
        case .bothAdded: "Keep Theirs"
        case .deletedByThem, .addedByUs, .bothDeleted: "Delete File"
        case .deletedByUs: "Keep Their Version"
        case .addedByThem: "Keep Added File"
        }
    }

    /// Both deleted: there is one answer, shown once.
    var hasOneAnswer: Bool { self == .bothDeleted }
}
