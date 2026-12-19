import SwiftUI

/// What the status bar says about the history list, pure so it is tested directly.
enum IDEGitStatusBarText {
    static func commits(loaded: Int, total: Int?, isFiltered: Bool, isComplete: Bool) -> String {
        if isFiltered { return loaded == 1 ? "1 match" : "\(loaded) matches" }
        if let total, total > loaded { return "\(loaded.formatted()) of \(total.formatted()) commits" }
        let count = max(loaded, total ?? 0)
        return count == 1 ? "1 commit" : "\(count.formatted()) commits"
    }

    static func sync(ahead: Int, behind: Int, hasUpstream: Bool) -> String {
        guard hasUpstream else { return "No upstream" }
        if ahead == 0, behind == 0 { return "Up to date" }
        return IDEGitToolbarRules.syncText(ahead: ahead, behind: behind) ?? "Up to date"
    }
}

/// The line under the cards: the branch, how it stands against its upstream, any operation in progress
/// and how much of the history is loaded.
struct IDEGitWorkspaceStatusBar: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }
    private var history: IDEGitHistoryStore { workspace.gitWorkspace.history }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitWorkspaceStatusBar")
        let branch = gitStatus.branchInfos.first(where: \.isCurrent)
        HStack(spacing: IDEAppearance.Spacing.md) {
            Label(gitStatus.currentBranch ?? "Detached HEAD", systemImage: "arrow.triangle.branch")
            Text(IDEGitStatusBarText.sync(
                ahead: gitStatus.sync?.ahead ?? branch?.ahead ?? 0,
                behind: gitStatus.sync?.behind ?? branch?.behind ?? 0,
                hasUpstream: branch?.upstream != nil
            ))
            if let operation = gitStatus.repositoryState.operation {
                let presentation = IDEGitOperationPresentation(operation: operation, currentBranch: gitStatus.currentBranch)
                Text(presentation.title).foregroundStyle(IDEAppearance.ColorToken.accent)
            }
            Spacer()
            Text(IDEGitStatusBarText.commits(
                loaded: history.loadedCommitCount, total: history.totalCommitCount,
                isFiltered: history.isFiltered, isComplete: history.isComplete
            ))
            if history.isLoading { ProgressView().controlSize(.mini) }
        }
        .font(IDEAppearance.Typography.caption)
        .foregroundStyle(IDEAppearance.ColorToken.muted)
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(height: 24)
    }
}
