import GitIntelligence
import SwiftUI

/// The actions on one branch (checkout, new branch from it, merge, rebase, rename, delete, web link). The
/// branch popup and the Git workspace's sidebar show it as a context menu, so both offer the same set.
struct IDEGitBranchMenu: View {
    @Environment(IDEWorkspace.self) private var workspace
    let branch: GitBranch
    /// Closes whatever hosts the menu (the popup); a no-op elsewhere.
    var dismiss: () -> Void = {}
    /// The Compare tab belongs to the History panel; a host that hides it leaves the item out.
    var offersCompare = true

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    var body: some View {
        if !branch.isCurrent {
            Button("Checkout") { dismiss(); gitStatus.checkout(branch) }
        }
        Button("New Branch from \(branch.name)…") { gitStatus.requestNewBranchPrompt(from: branch.name) }
        if !branch.isCurrent {
            Divider()
            if offersCompare {
                Button("Compare with \(gitStatus.currentBranch ?? "Current")") {
                    dismiss()
                    gitStatus.compare(with: branch.name)
                }
            }
            Button("Show Diff with Working Tree") {
                dismiss()
                workspace.diffs.openWorkingTreeDiff(against: .ref(branch.name), title: branch.name)
            }
        }
        if branch.kind == .remote || branch.upstream != nil {
            Button("Open on Web") { workspace.openBranchOnWeb(branch.shortName) }
        }
        if !branch.isCurrent {
            Divider()
            // Each of these shows what it would do (commits, conflicts, published history) before it runs.
            if let current = gitStatus.currentBranch {
                Button("Merge \(branch.name) into \(current)…") {
                    dismiss()
                    gitStatus.begin(.merge(source: branch.name, into: current))
                }
                Button("Rebase \(current) onto \(branch.name)…") {
                    dismiss()
                    gitStatus.begin(.rebase(branch: current, onto: branch.name))
                }
            }
        }
        if branch.kind == .local {
            let mergeTargets = gitStatus.localBranches.filter { $0 != branch.name && $0 != gitStatus.currentBranch }
            if !mergeTargets.isEmpty {
                Menu("Merge \(branch.name) into") {
                    ForEach(mergeTargets, id: \.self) { target in
                        Button(target) { dismiss(); gitStatus.begin(.merge(source: branch.name, into: target)) }
                    }
                }
            }
            let rebaseTargets = gitStatus.localBranches.filter { $0 != branch.name }
            if !rebaseTargets.isEmpty {
                Menu("Rebase \(branch.name) onto") {
                    ForEach(rebaseTargets, id: \.self) { target in
                        Button(target) { dismiss(); gitStatus.begin(.rebase(branch: branch.name, onto: target)) }
                    }
                }
            }
        }
        if branch.kind == .local {
            Divider()
            Button("Rename…") {
                gitStatus.sheets.present(.textPrompt(IDEGitTextPrompt(
                    title: "Rename Branch", message: "New name for \(branch.name).", placeholder: "Branch name",
                    initial: branch.name, confirmTitle: "Rename",
                    action: { gitStatus.renameBranch(branch.name, to: $0) }
                )))
            }
            if !branch.isCurrent {
                Button("Delete", role: .destructive) { gitStatus.deleteBranch(branch.name) }
                    .disabled(IDEGitPreferences.isProtected(branch.name))
            }
        } else {
            Divider()
            Button("Delete from \(branch.remoteName ?? "Remote")…", role: .destructive) {
                gitStatus.sheets.present(.confirm(IDEGitConfirmation(
                    title: "Delete Remote Branch?",
                    message: "\(branch.name) will be deleted on the remote for everyone.",
                    confirmTitle: "Delete",
                    isDestructive: true,
                    action: { gitStatus.deleteRemoteBranch(branch) }
                )))
            }
            .disabled(IDEGitPreferences.isProtected(branch.shortName))
        }
    }
}

extension IDEGitStatusModel {
    /// Asks for a name and creates a branch from `base` (HEAD when nil), switching to it.
    func requestNewBranchPrompt(from base: String?) {
        sheets.present(.textPrompt(IDEGitTextPrompt(
            title: "New Branch",
            message: base.map { "Create a branch from \($0) and switch to it." } ?? "Create a branch at HEAD and switch to it.",
            placeholder: "Branch name",
            confirmTitle: "Create",
            validate: { [weak self] name in
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { return "Enter a branch name." }
                if trimmed.hasPrefix("-") { return "A branch name cannot start with a dash." }
                if trimmed.contains(" ") { return "A branch name cannot contain spaces." }
                if self?.branchInfos.contains(where: { $0.kind == .local && $0.name == trimmed }) == true {
                    return "A branch named \(trimmed) already exists."
                }
                return nil
            },
            action: { [weak self] in self?.createBranch($0, from: base) }
        )))
    }
}
