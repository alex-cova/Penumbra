import SwiftUI

/// The right-hand pane of an Inspect Code run: the selected problem or
/// inspection, what it means, and the actions that apply to it.
struct IDEInspectionDetailView: View {
    @Environment(IDEWorkspace.self) private var workspace
    let run: IDEInspectionRun
    let selection: String?
    let nodes: [IDEInspectionResultsTree.Node]

    var body: some View {
        let selected = selection.flatMap { id in find(id, in: nodes) }
        ScrollView {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                if let selected, let code = selected.ruleCode, let rule = run.language.rule(code: code) {
                    Text(rule.title).font(IDEAppearance.Typography.sidebarHeader)
                    Text(rule.groupTitle).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                    Text(rule.summary).font(IDEAppearance.Typography.body)
                    if let entry = selected.entry {
                        Text(entry.inspection.message).font(IDEAppearance.Typography.body)
                        Text(entry.url.lastPathComponent + ":" + (selected.subtitle ?? ""))
                            .font(IDEAppearance.Typography.monoSmall)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                    actions(for: selected, rule: rule)
                } else {
                    Text("Select a problem or an inspection to see what can be done about it.")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(IDEAppearance.Spacing.md)
        }
    }

    @ViewBuilder
    private func actions(for node: IDEInspectionResultsTree.Node, rule: IDEInspectionRuleInfo) -> some View {
        let count = node.kind == .problem ? 1 : node.count
        VStack(alignment: .leading, spacing: 6) {
            if let entry = node.entry {
                Button("Show Quick Fixes…") { showQuickFixes(for: entry) }
            }
            if rule.hasQuickFix {
                Button("Apply Fix to All \(run.entries.filter { $0.inspection.id == rule.code }.count) Problems of This Kind") {
                    Task { await workspace.applyInspectionFixAll(ruleCode: rule.code, in: run) }
                }
            }
            Button("Disable Inspection") { workspace.disableInspection(code: rule.code, language: rule.language) }
            Button("Edit Inspection Settings…") { workspace.inspectionCommands.showInspectionSettings(code: rule.code, language: rule.language) }
            Button("Run Inspection on…") { workspace.presentRunInspectionByName(rule: rule) }
            Text("\(count) problem\(count == 1 ? "" : "s") selected")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .buttonStyle(.link)
    }

    /// Loads the fixes of a result (they need its file's text) and shows them as a menu at the pointer.
    private func showQuickFixes(for entry: IDEInspectionRun.Entry) {
        Task {
            let actions = await workspace.quickFixes(for: entry)
            workspace.popUpQuickFixMenu(actions) { [workspace, run] action in
                Task { await workspace.applyInspectionFix(action, to: entry, in: run) }
            }
        }
    }

    private func find(_ id: String, in nodes: [IDEInspectionResultsTree.Node]) -> IDEInspectionResultsTree.Node? {
        for node in nodes {
            if node.id == id {
                return node
            }
            if let found = find(id, in: node.children) {
                return found
            }
        }
        return nil
    }
}
