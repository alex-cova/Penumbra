import SwiftUI

/// The toolbar of an Inspect Code run: rerun/stop and summary, problem
/// navigation, filter field, view options, and result export.
struct IDEInspectionToolbar: View {
    @Environment(IDEWorkspace.self) private var workspace
    let run: IDEInspectionRun
    let nodes: [IDEInspectionResultsTree.Node]
    @Binding var filter: String
    @FocusState.Binding var isFilterFocused: Bool
    @FocusState.Binding var isListFocused: Bool
    @Binding var grouping: IDEInspectionResultsTree.Grouping
    @Binding var hidesResolved: Bool
    @Binding var showsExcluded: Bool
    @Binding var collapsed: Set<String>
    var move: (Int, [IDEInspectionResultsTree.Node]) -> Void

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            if run.state == .running {
                ProgressView().controlSize(.small)
                Text("Analyzing \(run.done) of \(run.total)")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                IDEIconButton(systemImage: "stop.fill", help: "Stop", tint: .red) { run.cancel() }
            } else {
                IDEIconButton(systemImage: "arrow.clockwise", help: "Rerun inspection") {
                    workspace.rerunInspection(run)
                }
                .keyboardShortcut(panelShortcut("r", modifiers: .command))
                Text(summary)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            Divider().frame(height: 14)
            IDEIconButton(systemImage: "chevron.up", help: "Previous problem") { move(-1, nodes) }
                .keyboardShortcut(panelShortcut(.upArrow, modifiers: [.control, .option]))
            IDEIconButton(systemImage: "chevron.down", help: "Next problem") { move(1, nodes) }
                .keyboardShortcut(panelShortcut(.downArrow, modifiers: [.control, .option]))
            Spacer(minLength: IDEAppearance.Spacing.sm)
            IDESearchField(text: $filter, placeholder: "Filter", font: IDEAppearance.Typography.caption, focused: $isFilterFocused)
                .frame(width: 140)
                .onKeyPress(.downArrow) {
                    isListFocused = true
                    return .handled
                }
                .onKeyPress(.escape) {
                    if filter.isEmpty {
                        return .ignored
                    }
                    filter = ""
                    return .handled
                }
            IDEIconMenu(systemImage: "line.3.horizontal.decrease.circle", help: "View options") {
                Picker("Group by", selection: $grouping) {
                    ForEach(IDEInspectionResultsTree.Grouping.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Hide Resolved", isOn: $hidesResolved)
                Toggle("Show Excluded", isOn: $showsExcluded)
                Divider()
                Button("Expand All") { collapsed = [] }
                Button("Collapse All") { collapsed = Set(allGroupIDs(nodes)) }
            }
            IDEIconMenu(systemImage: "square.and.arrow.up", help: "Export results") {
                Button("SARIF…") { workspace.exportInspectionRun(run, as: .sarif) }
                Button("HTML…") { workspace.exportInspectionRun(run, as: .html) }
            }
        }
        .ideIconButtonSize(.compact)
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    /// The results' own keys, only while the keyboard is in them: ⌘R is Go to Symbol and ⌃⌥↑ / ⌃⌥↓ step
    /// through bookmarks, and a button in the window sees a key before the menu bar does.
    private func panelShortcut(_ key: KeyEquivalent, modifiers: EventModifiers) -> KeyboardShortcut? {
        isListFocused || isFilterFocused ? KeyboardShortcut(key, modifiers: modifiers) : nil
    }

    private var summary: String {
        let count = run.entries.count
        let files = run.results.count
        let state = run.state == .cancelled ? " (stopped)" : ""
        if count == 0 {
            return "No problems found\(state)"
        }
        return "\(count) problem\(count == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")\(state)"
    }

    private func allGroupIDs(_ nodes: [IDEInspectionResultsTree.Node]) -> [String] {
        nodes.flatMap { node -> [String] in
            node.kind == .problem ? [] : [node.id] + allGroupIDs(node.children)
        }
    }
}
