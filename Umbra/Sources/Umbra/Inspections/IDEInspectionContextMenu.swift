import AppKit
import EditorIntelligence
import SwiftUI

/// The right-click menu of an Inspect Code result: navigation, quick fixes,
/// include/exclude, inspection management, and agent remediation.
struct IDEInspectionContextMenu: View {
    @Environment(IDEWorkspace.self) private var workspace
    let run: IDEInspectionRun
    let node: IDEInspectionResultsTree.Node

    @ViewBuilder
    var body: some View {
        if let entry = node.entry {
            Button("Jump to Source") { workspace.openInspectionResult(entry) }
            Button("Show Quick Fixes…") { showQuickFixes(for: entry) }
            Divider()
            if run.excludedKeys.contains(entry.key) {
                Button("Include") { run.include([entry.key]) }
            } else {
                Button("Exclude") { run.exclude([entry.key]) }
            }
            if let rule = run.language.rule(code: entry.inspection.id) {
                Button("Disable Inspection \u{201C}\(rule.title)\u{201D}") { workspace.disableInspection(code: rule.code, language: rule.language) }
                Button("Edit Inspection Settings…") { workspace.inspectionCommands.showInspectionSettings(code: rule.code, language: rule.language) }
                Button("Run Inspection on…") { workspace.presentRunInspectionByName(rule: rule) }
            }
            Divider()
            Button("Copy Description") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.inspection.message, forType: .string)
            }
            Button("Fix with Agent", systemImage: "sparkles") {
                workspace.agentEntry.fixProblem(ProblemRow(url: entry.url, diagnostic: entry.inspection.asDiagnostic()))
            }
        } else if node.kind == .group, let code = node.ruleCode, let rule = run.language.rule(code: code) {
            if rule.hasQuickFix {
                Button("Apply Fix to \(node.count) Problem\(node.count == 1 ? "" : "s")") {
                    Task { await workspace.applyInspectionFixAll(ruleCode: rule.code, in: run) }
                }
            }
            Button("Exclude All") { run.exclude(keys(in: node)) }
            Button("Include All") { run.include(keys(in: node)) }
            Divider()
            Button("Disable Inspection") { workspace.disableInspection(code: rule.code, language: rule.language) }
            Button("Edit Inspection Settings…") { workspace.inspectionCommands.showInspectionSettings(code: rule.code, language: rule.language) }
            Button("Run Inspection on…") { workspace.presentRunInspectionByName(rule: rule) }
        } else if node.kind == .file, let url = node.url {
            Button("Open File") {
                if let entry = firstEntry(in: node) { workspace.openInspectionResult(entry) } else { workspace.openInspectionFile(url) }
            }
            Button("Exclude All") { run.exclude(keys(in: node)) }
            Button("Include All") { run.include(keys(in: node)) }
        }
    }

    private func keys(in node: IDEInspectionResultsTree.Node) -> [String] {
        IDEInspectionResultsTree.problems(in: [node]).compactMap { $0.entry?.key }
    }

    private func firstEntry(in node: IDEInspectionResultsTree.Node) -> IDEInspectionRun.Entry? {
        IDEInspectionResultsTree.problems(in: [node]).first?.entry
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
}
