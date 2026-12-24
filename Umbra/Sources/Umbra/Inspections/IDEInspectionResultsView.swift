import AppKit
import EditorIntelligence
import SwiftUI

/// One Inspect Code run's tab in Problems: a grouped tree (inspection › file › problem), a
/// toolbar and, beside it, what the selection is and what can be done about it.
struct IDEInspectionResultsView: View {
    @Environment(IDEWorkspace.self) private var workspace
    let run: IDEInspectionRun

    @State private var grouping: IDEInspectionResultsTree.Grouping = .inspection
    @State private var hidesResolved = false
    @State private var showsExcluded = false
    @State private var filter = ""
    @State private var collapsed: Set<String> = []
    @State private var selection: String?
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isFilterFocused: Bool
    @FocusState private var isListFocused: Bool

    private var options: IDEInspectionResultsTree.Options {
        IDEInspectionResultsTree.Options(
            grouping: grouping, hidesResolved: hidesResolved, showsExcluded: showsExcluded, filter: filter,
            projectRoot: workspace.project.rootURL, language: run.language
        )
    }

    private var tree: [IDEInspectionResultsTree.Node] {
        IDEInspectionResultsTree.build(
            entries: run.entries, resolved: run.resolved, excluded: run.excludedKeys, options: options
        )
    }

    var body: some View {
        let nodes = tree
        let rows = IDEInspectionResultsTree.flatten(nodes, collapsed: collapsed)
        VStack(spacing: 0) {
            IDEInspectionToolbar(
                run: run, nodes: nodes, filter: $filter, isFilterFocused: $isFilterFocused,
                isListFocused: $isListFocused, grouping: $grouping, hidesResolved: $hidesResolved,
                showsExcluded: $showsExcluded, collapsed: $collapsed, move: move
            )
            Divider()
            if rows.isEmpty {
                emptyState
            } else {
                SplitPanes(minPrimary: 260, minSecondary: 220, storageKey: "umbra.inspections.split") {
                    list(rows)
                } secondary: {
                    IDEInspectionDetailView(run: run, selection: selection, nodes: nodes)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ideBottomTabFocus(on: $isListFocused)
    }

    private var emptyState: some View {
        IDEEmptyState(
            symbol: run.state == .running ? "magnifyingglass" : "checkmark.circle",
            title: run.state == .running ? "Analyzing…" : "No problems found"
        )
    }

    private func move(_ delta: Int, in nodes: [IDEInspectionResultsTree.Node]) {
        let problems = IDEInspectionResultsTree.problems(in: nodes)
        guard !problems.isEmpty else {
            return
        }
        let current = problems.firstIndex { $0.id == selection } ?? (delta > 0 ? -1 : problems.count)
        let next = min(max(current + delta, 0), problems.count - 1)
        select(problems[next])
    }

    private func select(_ node: IDEInspectionResultsTree.Node) {
        selection = node.id
        if let entry = node.entry { workspace.openInspectionResult(entry) }
    }

    // MARK: List

    private func list(_ rows: [(node: IDEInspectionResultsTree.Node, depth: Int)]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows, id: \.node.id) { row in
                        rowView(row.node, depth: row.depth)
                            .id(row.node.id)
                    }
                }
                .padding(.vertical, IDEAppearance.Spacing.xs)
            }
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleKey(press, rows: rows)
            }
            .ideSpeaksSelection(selection, isListFocused: isListFocused) { id in rows.first { $0.node.id == id }?.node.title }
            .onChange(of: selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func handleKey(
        _ press: KeyPress, rows: [(node: IDEInspectionResultsTree.Node, depth: Int)]
    ) -> KeyPress.Result {
        let current = rows.first { $0.node.id == selection }
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            let delta = press.key == .downArrow ? 1 : -1
            if let id = IDEListNeighbor.move(selection, in: rows.map(\.node.id), by: delta) {
                highlight(id)
            }
            return .handled
        case .rightArrow:
            typeahead.reset()
            guard let current, current.node.kind != .problem, collapsed.contains(current.node.id) else {
                return .ignored
            }
            toggle(current.node)
            return .handled
        case .leftArrow:
            return handleLeftArrow(current: current, rows: rows)
        case .return:
            return handleReturn(current: current)
        case .escape:
            typeahead.reset()
            if isFilterFocused {
                isFilterFocused = false
                return .handled
            }
            workspace.focusActiveEditor()
            return .handled
        default:
            return handleTypeahead(press, current: current, rows: rows)
        }
    }

    private func handleTypeahead(
        _ press: KeyPress,
        current: (node: IDEInspectionResultsTree.Node, depth: Int)?,
        rows: [(node: IDEInspectionResultsTree.Node, depth: Int)]
    ) -> KeyPress.Result {
        guard let character = IDEListTypeahead.character(from: press) else {
            return .ignored
        }
        if let node = IDEListTypeahead.match(
            query: typeahead.typed(character), in: rows.map(\.node), selected: current?.node, title: \.title
        ) {
            highlight(node.id)
        }
        return .handled
    }

    private func handleLeftArrow(
        current: (node: IDEInspectionResultsTree.Node, depth: Int)?,
        rows: [(node: IDEInspectionResultsTree.Node, depth: Int)]
    ) -> KeyPress.Result {
        typeahead.reset()
        guard let current else {
            return .ignored
        }
        if current.node.kind != .problem, !collapsed.contains(current.node.id) {
            toggle(current.node)
        } else if let index = rows.firstIndex(where: { $0.node.id == current.node.id }),
                  let parent = rows[..<index].last(where: { $0.depth < current.depth }) {
            highlight(parent.node.id)
        }
        return .handled
    }

    private func handleReturn(current: (node: IDEInspectionResultsTree.Node, depth: Int)?) -> KeyPress.Result {
        typeahead.reset()
        guard let current else {
            return .ignored
        }
        activate(current.node)
        return .handled
    }

    private func highlight(_ id: String) {
        selection = id
        isListFocused = true
    }

    private func activate(_ node: IDEInspectionResultsTree.Node) {
        if node.kind == .problem {
            select(node)
        } else {
            highlight(node.id)
            toggle(node)
        }
        isListFocused = true
    }

    private func rowView(_ node: IDEInspectionResultsTree.Node, depth: Int) -> some View {
        IDEInspectionResultRow(
            node: node,
            depth: depth,
            isSelected: selection == node.id,
            isExpanded: !collapsed.contains(node.id),
            onSelect: {
                if node.kind == .problem {
                    select(node)
                } else {
                    highlight(node.id)
                    toggle(node)
                }
            },
            onActivate: { activate(node) },
            menu: { IDEInspectionContextMenu(run: run, node: node) }
        )
    }

    private func toggle(_ node: IDEInspectionResultsTree.Node) {
        if collapsed.contains(node.id) { collapsed.remove(node.id) } else { collapsed.insert(node.id) }
    }

}

private struct IDEInspectionResultRow<Menu: View>: View {
    let node: IDEInspectionResultsTree.Node
    let depth: Int
    let isSelected: Bool
    let isExpanded: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void
    @ViewBuilder let menu: () -> Menu

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            if node.kind == .problem {
                Image(systemName: IDEProblemStyle.symbol(for: Self.diagnosticSeverity(node.severity)))
                    .font(.system(size: 11))
                    .foregroundStyle(IDEProblemStyle.color(for: Self.diagnosticSeverity(node.severity)))
                    .frame(width: 14)
            } else {
                IDEDisclosureChevron(isExpanded: isExpanded, width: 14)
                if node.kind == .file { Image(systemName: "doc.text").font(.system(size: 10)) }
            }
            Text(node.title)
                .font(node.kind == .problem ? IDEAppearance.Typography.body : IDEAppearance.Typography.sidebarHeader)
                .foregroundStyle(node.isExcluded || node.isResolved
                    ? IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected)
                    : IDEAppearance.ColorToken.foreground)
                .strikethrough(node.isExcluded || node.isResolved)
                .lineLimit(1)
            if let subtitle = node.subtitle, node.kind != .problem {
                Text(subtitle)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 8)
            if node.kind == .problem {
                Text(node.subtitle ?? "")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
            } else {
                Text("\(node.count)")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
            }
        }
        .padding(.leading, IDEAppearance.Spacing.md + CGFloat(depth) * 14)
        .padding(.trailing, IDEAppearance.Spacing.md)
        .padding(.vertical, 3)
        .background(IDERowFill(isSelected: isSelected, isHovering: isHovering))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2, perform: onActivate)
        .simultaneousGesture(TapGesture().onEnded(onSelect))
        .contextMenu { menu() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(node.kind == .problem ? "Problem: \(node.title)" : "\(node.title), \(node.count) problems")
        .accessibilityValue(accessibilityState)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .ideRowActions(select: onSelect, open: onActivate)
    }

    /// What the icon, strikethrough and chevron say.
    private var accessibilityState: String {
        [
            node.kind == .problem ? IDEProblemStyle.label(for: Self.diagnosticSeverity(node.severity)) : nil,
            node.kind == .problem ? node.subtitle : nil,
            node.isResolved ? "Resolved" : (node.isExcluded ? "Excluded" : nil),
            node.kind == .problem ? nil : (isExpanded ? "Expanded" : "Collapsed")
        ].compactMap { $0 }.joined(separator: ", ")
    }

    private static func diagnosticSeverity(_ severity: IDEInspectionSeverity?) -> DiagnosticSeverity {
        switch severity {
        case .error:
            .error
        case .warning:
            .warning
        case .weakWarning, .noHighlighting:
            .hint
        case .info:
            .information
        case nil:
            .information
        }
    }
}

/// Lets an `NSMenuItem` run a closure: the item holds it through `representedObject`.
final class IDEMenuClosure: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) { self.handler = handler }

    @objc func fire() { handler() }
}
