import Foundation
import GitIntelligence

/// Words for the undo history: pure, so the rules are tested without a view.
enum IDEGitUndoPresentation {
    /// What each step of an undo does.
    static func lines(for assessment: GitUndoAssessment) -> [String] {
        assessment.steps.map { step in
            switch step {
            case .resetCurrent(let hash): "Move the current branch back to \(short(hash)). Uncommitted changes stay."
            case .moveBranch(let name, _, let to): "Move \(name) back to \(short(to))."
            case .createBranch(let name, let at): "Bring \(name) back at \(short(at))."
            case .deleteBranch(let name, _): "Remove \(name), which this created."
            }
        }
    }

    /// One line per record for the list: what moved and where.
    static func summary(_ record: GitOperationRecord) -> String {
        if record.branchChanges.isEmpty {
            return "HEAD \(short(record.headBefore)) → \(short(record.headAfter))"
        }
        let parts = record.branchChanges.prefix(2).map { change -> String in
            switch (change.before, change.after) {
            case (nil, let after?): return "\(change.name) created at \(short(after))"
            case (let before?, nil): return "\(change.name) deleted (was \(short(before)))"
            default: return "\(change.name) \(short(change.before)) → \(short(change.after))"
            }
        }
        let more = record.branchChanges.count > 2 ? " and \(record.branchChanges.count - 2) more" : ""
        return parts.joined(separator: ", ") + more
    }

    static func when(_ date: Date, now: Date = Date()) -> String {
        if abs(now.timeIntervalSince(date)) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// Whether the recovery points are still kept, for the row's footnote.
    static func recoveryNote(_ record: GitOperationRecord, now: Date = Date()) -> String {
        if record.undoneAt != nil { return "Undone" }
        if !record.isBackedUp { return "No backup kept: undo works while Git still has the commits" }
        if record.recoveryRefs.isEmpty { return "Recovery point expired" }
        let days = Int((record.expiry.timeIntervalSince(now) / 86400).rounded(.up))
        return days <= 1 ? "Kept for another day" : "Kept for \(days) more days"
    }

    private static func short(_ hash: String?) -> String { hash.map { String($0.prefix(7)) } ?? "none" }
}
