import SwiftUI

/// Settings ▸ Project ▸ Version Control: how Update Project integrates, which branches are
/// protected, and the opt-in background fetch.
struct IDEGitSettingsSection: View {
    @State private var rebase = IDEGitPreferences.updateStrategy == .rebase
    @State private var asksBeforeUpdate = IDEGitPreferences.asksBeforeUpdate
    @State private var protectedBranches = UserDefaults.standard.string(forKey: IDEGitPreferences.protectedBranchesKey)
        ?? IDEGitPreferences.defaultProtectedBranches
    @State private var fetchMinutes = IDEGitPreferences.fetchIntervalMinutes
    @State private var retentionDays = IDEGitPreferences.recoveryRetentionDays
    @State private var keepsBackups = IDEGitPreferences.keepsRecoveryReferences
    @State private var writesCommitGraph = IDEGitPreferences.writesCommitGraph
    @State private var workspaceEnabled = UserDefaults.standard.bool(forKey: IDEGitPreferences.workspaceEnabledKey)

    var body: some View {
        IDESettingsSection(
            "Version Control",
            footer: "Protected branches refuse a force push and a delete from here. Patterns may use * (release/*). Background fetch is off at 0 " +
                "and only runs while Umbra is the active app; it never asks for a password."
        ) {
            IDESettingsPicker("Update Project", selection: $rebase) {
                Text("Merge").tag(false)
                Text("Rebase").tag(true)
            }
            .onChange(of: rebase) { IDEGitPreferences.updateStrategy = rebase ? .rebase : .merge }
            IDESettingsToggle(
                "Ask Before Updating",
                isOn: $asksBeforeUpdate,
                detail: "Off updates with the choice above and saves uncommitted changes around it."
            )
            .onChange(of: asksBeforeUpdate) { IDEGitPreferences.asksBeforeUpdate = asksBeforeUpdate }
            IDESettingsRow("Protected Branches") {
                IDETextField(text: $protectedBranches, placeholder: "main, master", font: IDEAppearance.Typography.monoSmall)
                    .onChange(of: protectedBranches) {
                        UserDefaults.standard.set(protectedBranches, forKey: IDEGitPreferences.protectedBranchesKey)
                    }
            }
            IDEPreferencesStepper(
                title: "Fetch Every", value: $fetchMinutes, range: 0...240, step: 5,
                valueWidth: 56, valueSuffix: " min"
            )
            .onChange(of: fetchMinutes) { IDEGitPreferences.fetchIntervalMinutes = fetchMinutes }
            IDESettingsToggle(
                "Keep Undo Backups in the Repository",
                isOn: $keepsBackups,
                detail: "Writes refs/umbra/recovery/* so a reset or deleted branch can be undone after Git cleans up. " +
                    "They are real references: other Git tools list them and git push --mirror sends them. Off by default; Undo History works without them while Git still has the commits."
            )
            .onChange(of: keepsBackups) { IDEGitPreferences.keepsRecoveryReferences = keepsBackups }
            IDEPreferencesStepper(
                title: "Keep Backups For", value: $retentionDays, range: 1...365, step: 1,
                valueWidth: 64, valueSuffix: " days"
            )
            .disabled(!keepsBackups)
            .onChange(of: retentionDays) { IDEGitPreferences.recoveryRetentionDays = retentionDays }
            IDESettingsToggle(
                "Speed Up History in Large Repositories",
                isOn: $writesCommitGraph,
                detail: "Writes Git's commit-graph cache (.git/objects/info/commit-graph) once for a repository of 20,000 commits or more that has none. " +
                    "It is a cache file, not a reference: pushes never send it, Git rebuilds it during gc, and deleting it is safe. It is shown in the Git console."
            )
            .onChange(of: writesCommitGraph) { IDEGitPreferences.writesCommitGraph = writesCommitGraph }
            IDESettingsToggle(
                "Git Workspace (Preview)",
                isOn: $workspaceEnabled,
                detail: "A full-window history graph with a ref sidebar, commit inspector and staging. Shows Git ▸ Git Workspace."
            )
            .onChange(of: workspaceEnabled) { IDEGitPreferences.workspaceEnabled = workspaceEnabled }
        }
    }
}
