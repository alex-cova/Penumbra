import GitIntelligence
import SwiftUI

/// Undo History: what Umbra moved in this repository, each with a guarded Undo, and the reflog for
/// whatever else changed a branch.
struct IDEGitUndoHistoryView: View {
    @Environment(IDEWorkspace.self) private var workspace

    private enum Tab: String, CaseIterable, Identifiable {
        case operations = "Operations"
        case reflog = "Reflog"
        var id: String { rawValue }
    }

    @State private var tab = Tab.operations

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }
    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitUndoHistoryView")
        VStack(spacing: 0) {
            header
            switch tab {
            case .operations: operations
            case .reflog: reflog
            }
        }
        .onAppear {
            gitStatus.reloadOperationJournal()
            gitStatus.loadReflog()
        }
        .onChange(of: gitStatus.refsGeneration) {
            gitStatus.reloadOperationJournal()
            gitStatus.loadReflog()
        }
    }

    private var header: some View {
        HStack(spacing: IDEAppearance.Spacing.md) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            Text(tab == .operations
                 ? "Commits, resets, merges, rebases and deletes made from Umbra. Undo never touches a remote or overwrites uncommitted work."
                 : "Everything Git recorded for HEAD, including changes made outside Umbra.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(IDEAppearance.Spacing.md)
    }

    // MARK: Operations

    @ViewBuilder
    private var operations: some View {
        if gitStatus.operationJournal.isEmpty {
            empty("Nothing to undo yet", detail: "A commit, reset, merge, rebase, cherry-pick or branch delete made here shows up with an Undo.")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(gitStatus.operationJournal) { record in
                        operationRow(record)
                    }
                }
            }
        }
    }

    private func operationRow(_ record: GitOperationRecord) -> some View {
        let assessment = gitStatus.undoAssessments[record.id]
        let undone = record.undoneAt != nil
        let blocker = assessment?.blockers.first
        return HStack(alignment: .top, spacing: IDEAppearance.Spacing.md) {
            Image(systemName: undone ? "checkmark.circle" : "clock.arrow.circlepath")
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title)
                    .font(IDEAppearance.Typography.body.weight(.semibold))
                    .foregroundStyle(undone ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.foreground)
                Text(IDEGitUndoPresentation.summary(record))
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(blocker.map { "Can't undo now: \($0)" } ?? IDEGitUndoPresentation.recoveryNote(record))
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(blocker == nil ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.gitConflict)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Text(IDEGitUndoPresentation.when(record.date))
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            if !undone {
                Button("Undo…") { gitStatus.requestUndo(record) }
                    .controlSize(.small)
                    .help(blocker ?? "Take this back")
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.sm)
        .contentShape(Rectangle())
        .contextMenu {
            if !undone { Button("Undo…") { gitStatus.requestUndo(record) } }
            if record.recoveryPoint != nil {
                Button("Recover as New Branch…") { gitStatus.requestRecoveryBranch(for: record) }
                Button("Copy Old Revision") { copy(record.recoveryPoint ?? "") }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(record.title), \(IDEGitUndoPresentation.when(record.date)). \(IDEGitUndoPresentation.summary(record))")
    }

    // MARK: Reflog

    @ViewBuilder
    private var reflog: some View {
        if gitStatus.reflogEntries.isEmpty {
            empty("No reflog", detail: "This repository has no HEAD history yet.")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(gitStatus.reflogEntries) { entry in
                        reflogRow(entry)
                    }
                }
            }
        }
    }

    private func reflogRow(_ entry: GitReflogEntry) -> some View {
        HStack(spacing: IDEAppearance.Spacing.md) {
            Text("HEAD@{\(entry.index)}")
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(width: 84, alignment: .leading)
            Text(entry.shortHash)
                .font(IDEAppearance.Typography.monoSmall)
                .frame(width: 62, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.message).font(IDEAppearance.Typography.body).lineLimit(1)
                Text(entry.subject)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(IDEGitUndoPresentation.when(entry.date))
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.xs)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { show(entry) }
        .contextMenu {
            Button("Show in Graph") { show(entry) }
            Button("New Branch Here…") { gitStatus.requestBranch(atReflogEntry: entry) }
            Button("Checkout (Detached)") { gitStatus.checkoutRevision(entry.hash) }
            Divider()
            Button("Copy Revision") { copy(entry.hash) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.message), \(entry.subject), \(IDEGitUndoPresentation.when(entry.date))")
        .accessibilityAction(named: "Show in Graph") { show(entry) }
    }

    // MARK: Helpers

    private func show(_ entry: GitReflogEntry) {
        controller.destination = .history
        controller.reveal(entry.hash)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func empty(_ title: String, detail: String) -> some View {
        VStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: "arrow.uturn.backward.circle")
                .font(.system(size: 26))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(title).font(IDEAppearance.Typography.body.weight(.semibold))
            Text(detail)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
