import AppKit
import GitIntelligence
import SwiftUI

/// The Worktrees destination: every worktree of the repository with its branch, state and owner, and the
/// actions that make them useful: open in a window or terminal, create, lock, remove safely, prune.
struct IDEGitWorktreesView: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }
    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitWorktreesView")
        let current = gitStatus.repositoryRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if controller.worktrees.isEmpty {
                        Text("No worktrees yet. A worktree checks out a second branch in its own folder.")
                            .font(IDEAppearance.Typography.body)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .padding(IDEAppearance.Spacing.lg)
                    }
                    ForEach(Array(controller.worktrees.enumerated()), id: \.element.path) { index, tree in
                        row(tree, isMain: index == 0, isCurrent: URL(fileURLWithPath: tree.path).standardizedFileURL.path == current)
                        Divider().overlay(IDEAppearance.ColorToken.border)
                    }
                }
            }
        }
        .onAppear { controller.reloadWorktrees() }
    }

    private var header: some View {
        HStack(spacing: IDEAppearance.Spacing.md) {
            Text("Worktrees let you work on another branch in its own folder without stashing or switching here.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .lineLimit(2)
            Spacer(minLength: 0)
            if controller.worktrees.contains(where: \.isPrunable) {
                Button("Prune Missing") { gitStatus.pruneWorktrees() }
                    .help("Forget worktrees whose folders are gone")
            }
            Button("New Worktree…") { gitStatus.requestNewWorktree() }
        }
        .controlSize(.small)
        .padding(IDEAppearance.Spacing.md)
    }

    private func row(_ tree: GitWorktree, isMain: Bool, isCurrent: Bool) -> some View {
        let owned = controller.agentWorktreePaths.contains(URL(fileURLWithPath: tree.path).standardizedFileURL.path)
        let state = controller.worktreeStates[tree.path]
        let url = URL(fileURLWithPath: tree.path)
        return HStack(spacing: IDEAppearance.Spacing.md) {
            Image(systemName: isCurrent ? "checkmark.circle.fill" : tree.isLocked ? "lock" : "square.on.square")
                .foregroundStyle(isCurrent ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.muted)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    Text(title(tree)).font(IDEAppearance.Typography.body).fontWeight(.semibold)
                    Text(String(tree.head.prefix(7))).font(IDEAppearance.Typography.monoSmall).foregroundStyle(IDEAppearance.ColorToken.muted)
                    ForEach(badges(tree, isMain: isMain, isCurrent: isCurrent, owned: owned), id: \.self) { badge in
                        Text(badge)
                            .font(IDEAppearance.Typography.caption)
                            .padding(.horizontal, 5)
                            .background(IDEAppearance.ColorToken.selection.opacity(0.6), in: Capsule())
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                }
                Text(tree.path)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(IDEGitWorktreePresentation.stateText(state: state, tree: tree))
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(state?.isDirty == true || tree.isPrunable ? IDEAppearance.ColorToken.gitModified : IDEAppearance.ColorToken.muted)
            }
            Spacer(minLength: 0)
            if !isCurrent, !tree.isPrunable {
                Button("Open") { IDEGitRepositoryOpening.open(url) }
                    .controlSize(.small)
                    .help("Open this worktree in its own window")
            }
            Menu {
                menuItems(tree, url: url, isMain: isMain, isCurrent: isCurrent, owned: owned)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Worktree actions")
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(minHeight: 60)
        .contentShape(Rectangle())
        .contextMenu { menuItems(tree, url: url, isMain: isMain, isCurrent: isCurrent, owned: owned) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(IDEGitWorktreePresentation.spoken(title: title(tree), badges: badges(tree, isMain: isMain, isCurrent: isCurrent, owned: owned),
                                                              state: IDEGitWorktreePresentation.stateText(state: state, tree: tree)))
    }

    @ViewBuilder
    private func menuItems(_ tree: GitWorktree, url: URL, isMain: Bool, isCurrent: Bool, owned: Bool) -> some View {
        if !isCurrent, !tree.isPrunable { Button("Open in New Window") { IDEGitRepositoryOpening.open(url) } }
        if tree.branch != nil, !tree.head.isEmpty {
            Button("Show in Graph") {
                controller.destination = .history
                controller.reveal(tree.head)
            }
        }
        if !tree.isPrunable {
            Button("Open in Terminal") { controller.openTerminal(at: url) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tree.path, forType: .string)
        }
        if !isMain {
            Divider()
            if tree.isLocked {
                Button("Unlock") { gitStatus.unlockWorktree(tree) }
            } else if !owned {
                Button("Lock") { gitStatus.lockWorktree(tree) }
            }
            Button("Remove…", role: .destructive) {
                gitStatus.requestRemoveWorktree(tree, isCurrentWindow: isCurrent, isAgentOwned: owned)
            }
            .disabled(tree.isPrunable)
        }
    }

    private func badges(_ tree: GitWorktree, isMain: Bool, isCurrent: Bool, owned: Bool) -> [String] {
        IDEGitWorktreePresentation.badges(tree: tree, isMain: isMain, isCurrent: isCurrent, isAgentOwned: owned)
    }

    private func title(_ tree: GitWorktree) -> String {
        if tree.isBare { return "(bare)" }
        return tree.branch ?? (tree.isDetached ? "Detached HEAD" : "(unknown)")
    }
}

/// Words for a worktree row. Pure.
enum IDEGitWorktreePresentation {
    static func badges(tree: GitWorktree, isMain: Bool, isCurrent: Bool, isAgentOwned: Bool) -> [String] {
        var result: [String] = []
        if isCurrent { result.append("this window") }
        if isMain { result.append("main") }
        if tree.isLocked { result.append(tree.lockReason.map { "locked: \($0)" } ?? "locked") }
        if isAgentOwned { result.append("agent") }
        if tree.isPrunable { result.append("missing") }
        return result
    }

    static func stateText(state: GitWorktreeState?, tree: GitWorktree) -> String {
        if tree.isPrunable { return "Its folder is gone. Prune forgets it." }
        guard let state else { return tree.isBare ? "Bare repository" : "Reading…" }
        return state.changedCount == 0 ? "Clean" : "\(state.changedCount) changed \(state.changedCount == 1 ? "file" : "files")"
    }

    static func spoken(title: String, badges: [String], state: String) -> String {
        ([title] + badges + [state]).joined(separator: ", ")
    }
}
