import Foundation
import GitIntelligence

/// The Undo History destination's actions: the journal of what Umbra moved, guarded undo, recovery into a
/// new branch, and the reflog for everything else.
extension IDEGitStatusModel {
    /// Reads the journal and judges the newest entries (one run of read-only git each), off the main actor.
    func reloadOperationJournal() {
        guard let rootURL else { return }
        let pruned = hasPrunedRecovery
        hasPrunedRecovery = true
        Task { [weak self] in
            guard let self, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            if !pruned { await repo.pruneRecovery() }
            let records = await repo.operationJournal().records()
            var assessments: [UUID: GitUndoAssessment] = [:]
            for record in records.prefix(25) where record.undoneAt == nil {
                assessments[record.id] = await repo.assessUndo(record)
            }
            guard self.rootURL == rootURL else { return }
            self.operationJournal = records
            self.undoAssessments = assessments
        }
    }

    func loadReflog() {
        guard let rootURL else { return }
        Task { [weak self] in
            guard let self, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            let entries = (try? await repo.reflog()) ?? []
            guard self.rootURL == rootURL else { return }
            self.reflogEntries = entries
        }
    }

    /// Looks again at whether `record` can be undone, then asks.
    func requestUndo(_ record: GitOperationRecord) {
        guard let rootURL else { return }
        Task { [weak self] in
            guard let self, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            let assessment = await repo.assessUndo(record)
            self.undoAssessments[record.id] = assessment
            self.sheets.present(.undo(IDEGitUndoRequest(record: record, assessment: assessment)))
        }
    }

    /// Takes `record` back. Inside the mutation lane it is judged once more, and it is itself journaled.
    func performUndo(_ record: GitOperationRecord) {
        afterSaving(before: "undoing") { [self] in
            runGitAction({ repo in
                try await repo.undo(record)
                return "Undid \(record.title)"
            }, journal: "Undo: \(record.title)", onSuccess: { [weak self] in self?.onWorkingTreeChanged?() })
        }
    }

    /// Asks for a name and puts a branch at the old state, whatever else has changed since.
    func requestRecoveryBranch(for record: GitOperationRecord) {
        guard let point = record.recoveryPoint else { return }
        sheets.present(.textPrompt(IDEGitTextPrompt(
            title: "Recover as New Branch",
            message: "A branch at \(point.prefix(7)), the state before \(record.title). Nothing else changes.",
            placeholder: "Branch name",
            initial: "recovered-\(point.prefix(7))",
            confirmTitle: "Create Branch",
            action: { [weak self] name in
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { self?.fail("Enter a branch name."); return }
                self?.runGitAction({ try await $0.createBranch(trimmed, startPoint: point, checkout: false) })
            }
        )))
    }

    /// A reflog entry as a branch, for the cases Umbra's own journal does not cover.
    func requestBranch(atReflogEntry entry: GitReflogEntry) {
        sheets.present(.textPrompt(IDEGitTextPrompt(
            title: "New Branch from Reflog",
            message: "A branch at \(entry.shortHash): \(entry.subject)",
            placeholder: "Branch name",
            initial: "recovered-\(entry.shortHash)",
            confirmTitle: "Create Branch",
            action: { [weak self] name in
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { self?.fail("Enter a branch name."); return }
                self?.runGitAction({ try await $0.createBranch(trimmed, startPoint: entry.hash, checkout: false) })
            }
        )))
    }
}
