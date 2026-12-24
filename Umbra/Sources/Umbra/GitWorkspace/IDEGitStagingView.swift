import GitIntelligence
import SwiftUI

/// The Changes destination: the commit composer (subject and description), the staged and unstaged
/// files (drag a row to the other section to move it) and, in the inspector beside it, the diff of the
/// selected file (`IDEGitStagingDiffInspector`). It reuses the sidebar's file list and the model's
/// selection, so staging here and in the sidebar's Changes tab are the same state.
struct IDEGitStagingView: View {
    @Environment(IDEWorkspace.self) private var workspace
    @FocusState private var messageFocused: Bool
    @FocusState private var isListFocused: Bool

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitStagingView")
        VStack(spacing: 0) {
            IDEGitOperationBanner(gitStatus: gitStatus)
            if IDEGitChrome.showsCommitControls(gitStatus.refreshState) {
                IDEGitCommitComposer(
                    gitStatus: gitStatus,
                    style: .subjectAndBody,
                    focus: $messageFocused,
                    onArrowDown: {
                        let rows = IDEGitChangeRows.listed(in: gitStatus.changes)
                        guard !rows.isEmpty else { return false }
                        if gitStatus.selectedChange == nil { gitStatus.moveChangeSelection(by: 1, in: rows) }
                        isListFocused = true
                        return true
                    },
                    onEscape: { messageFocused = false }
                )
                header
                IDEChangesFileList(
                    gitStatus: gitStatus,
                    changes: gitStatus.changes,
                    selectedChanges: gitStatus.selectedChanges,
                    selectedChange: gitStatus.selectedChange,
                    refreshState: gitStatus.refreshState,
                    isBusy: gitStatus.isBusy,
                    listIsFocused: isListFocused,
                    isListFocused: $isListFocused,
                    messageFocused: $messageFocused,
                    showsEmptySections: true
                )
                .equatable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                status
            } else {
                IDEEmptyState(symbol: "tray", title: "No repository status yet")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: isListFocused) { _, focused in workspace.isChangesListFocused = focused }
        .onDisappear { workspace.isChangesListFocused = false }
    }

    private var header: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Text("Changed files")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
            Text(gitStatus.changes.count, format: .number)
                .font(IDEAppearance.Typography.tabLabel.monospacedDigit())
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Spacer(minLength: 0)
            Button("Stage All") { gitStatus.stageAll() }
                .disabled(gitStatus.changes.allSatisfy { $0.unstaged == nil })
            Button("Unstage All") { gitStatus.unstageAll() }
                .disabled(gitStatus.changes.allSatisfy { $0.staged == nil || $0.staged == .conflicted })
            IDEIconMenu(systemImage: "ellipsis", help: "Discard and stash") {
                Button("Discard All Unstaged Changes…", role: .destructive) {
                    workspace.revertChanges(gitStatus.changes.filter { $0.unstaged != nil }.map(\.path))
                }
                .disabled(gitStatus.changes.allSatisfy { $0.unstaged == nil })
                Divider()
                Button("Stash Changes…") { gitStatus.requestStashChanges() }
                Button("Open Changes in Multibuffer") { workspace.openChangesInMultiBuffer() }
                    .disabled(gitStatus.changes.isEmpty)
                Button("Open Staged Changes in Multibuffer") { workspace.openChangesInMultiBuffer(scope: .staged) }
                    .disabled(gitStatus.changes.allSatisfy { $0.staged == nil })
            }
            .accessibilityLabel("More changes actions")
        }
        .buttonStyle(.plain)
        .font(IDEAppearance.Typography.caption)
        .foregroundStyle(IDEAppearance.ColorToken.accent)
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.xxs)
        .frame(minHeight: IDEAppearance.Spacing.iconButton)
        .background(IDEAppearance.ColorToken.card)
    }

    @ViewBuilder
    private var status: some View {
        if !gitStatus.actionStatus.isEmpty {
            Text(gitStatus.actionStatus)
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(gitStatus.actionFailed ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, IDEAppearance.Spacing.md)
                .padding(.vertical, IDEAppearance.Spacing.xs)
        }
    }
}

/// The inspector while the Changes destination shows: the selected file's diff, in which a selection
/// of lines can be staged or unstaged from the context menu.
struct IDEGitStagingDiffInspector: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    private var preview: IDEGitChangeDiff.Preview? {
        guard let row = gitStatus.selectedChange else { return nil }
        return IDEGitChangeDiff.preview(of: row.path, section: row.section, in: gitStatus.changes)
    }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitStagingDiffInspector")
        if let preview {
            VStack(spacing: 0) {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Text(gitStatus.selectedChangePath.map { ($0 as NSString).lastPathComponent } ?? "")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    IDEIconButton(systemImage: "arrow.up.left.and.arrow.down.right", help: "Open in Diff Viewer") {
                        workspace.showSelectedChangeDiff()
                    }
                }
                .padding(.leading, IDEAppearance.Spacing.sm)
                .padding(.trailing, IDEAppearance.Spacing.xs)
                .frame(height: IDEAppearance.Spacing.iconButton)
                IDEEmbeddedDiffView(
                    workspace: workspace,
                    request: preview.request,
                    siblings: preview.siblings,
                    settingsPrefix: IDEDiffSettings.changesPrefix,
                    defaultLayout: .sideBySide,
                    reloadEpoch: gitStatus.lastAppliedRefreshEpoch,
                    reloadPaths: gitStatus.refreshedRelativePaths,
                    reloadRelativePath: preview.relativePath,
                    onRequestChanged: { request in
                        guard let path = request.filePath else { return }
                        let section: IDEGitChangeSection = request.indexAction == .unstage ? .staged : .unstaged
                        gitStatus.selectChange(row: IDEGitListedChange(section: section, path: path))
                    }
                )
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "plus.forwardslash.minus").font(.system(size: 24)).foregroundStyle(IDEAppearance.ColorToken.muted)
                Text("Select a changed file to see its diff.\nSelect lines in the diff and right-click to stage or unstage just those.")
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .multilineTextAlignment(.center)
            }
            .padding(IDEAppearance.Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The Stashes destination's inspector: the selected stash file against the commit the stash was made on.
struct IDEGitStashDiffInspector: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    /// The selected stash and file, as the diff requests for the file and for its neighbours.
    private var selection: (stash: GitStash, change: GitStashChange, request: IDEDiffRequest, siblings: [IDEDiffRequest])? {
        guard let hash = gitStatus.selectedStashHash, let stash = gitStatus.stashes.first(where: { $0.hash == hash }),
              let id = gitStatus.selectedStashFileID, let change = gitStatus.stashFiles.first(where: { $0.id == id }),
              let root = gitStatus.repositoryRootPath else { return nil }
        func request(_ change: GitStashChange) -> IDEDiffRequest {
            IDEDiffRequest.stashFile(
                hash: stash.hash, label: stash.ref, path: change.file.path, oldPath: change.file.oldPath,
                isUntracked: change.isUntracked, repositoryRoot: root)
        }
        return (stash, change, request(change), gitStatus.stashFiles.map(request))
    }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitStashDiffInspector")
        if let selection {
            VStack(spacing: 0) {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Text("\(selection.stash.ref) · \((selection.change.file.path as NSString).lastPathComponent)")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    IDEIconButton(systemImage: "arrow.up.left.and.arrow.down.right", help: "Open in Diff Viewer") {
                        workspace.openStashDiff(stash: selection.stash, change: selection.change)
                    }
                }
                .padding(.leading, IDEAppearance.Spacing.sm)
                .padding(.trailing, IDEAppearance.Spacing.xs)
                .frame(height: IDEAppearance.Spacing.iconButton)
                IDEEmbeddedDiffView(
                    workspace: workspace,
                    request: selection.request,
                    siblings: selection.siblings,
                    settingsPrefix: IDEDiffSettings.embeddedPrefix,
                    defaultLayout: .unified,
                    reloadEpoch: 0,
                    reloadPaths: [],
                    reloadRelativePath: nil,
                    onRequestChanged: { request in
                        // Previous/Next File inside the viewer moves the list's selection with it.
                        guard let path = request.filePath,
                              let change = gitStatus.stashFiles.first(where: { $0.file.path == path }) else { return }
                        gitStatus.selectedStashFileID = change.id
                    }
                )
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "archivebox").font(.system(size: 24)).foregroundStyle(IDEAppearance.ColorToken.muted)
                Text("Select a stash, then one of its files, to see what it holds.")
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .multilineTextAlignment(.center)
            }
            .padding(IDEAppearance.Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
