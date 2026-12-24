import EditorIntelligence
import SwiftUI

/// The sidebar's Structure tab, listing the type at the caret and its members.
struct IDEStructurePanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isFocused: Bool

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEStructurePanel")
        let store = workspace.structure.store
        VStack(alignment: .leading, spacing: 0) {
            if let root = store.root {
                tree(store, root: root)
            } else {
                emptyState(store.message ?? "No outline for this file")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(IDEAppearance.ColorToken.panel)
        // Edits and caret moves do nothing while this tab is hidden; the tree is built when it appears.
        .onAppear { workspace.structure.refresh() }
        .ideSidebarFocus(.structure, on: $isFocused)
    }

    private func tree(_ store: IDEStructureStore, root: StructureNode) -> some View {
        let rows = store.rows
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        IDEStructureRowView(
                            row: row,
                            isSelected: store.selectedID == row.id,
                            onToggle: { store.toggle(row.node) },
                            onSelect: {
                                store.select(row.id)
                                isFocused = true
                                workspace.structure.selectNode(row.node)
                            }
                        )
                        .id(row.id)
                        .contextMenu {
                            // A test class or test method runs or debugs from here, as in IntelliJ.
                            if let target = workspace.structureTestTarget(for: row.node) {
                                Button("Run ‘\(target.title)’") { workspace.javaRun.runTests(scope: target.scope, title: target.title) }
                                Button("Debug ‘\(target.title)’") { workspace.javaRun.debugTests(scope: target.scope, title: target.title) }
                            }
                        }
                    }
                }
                .padding(.vertical, IDEAppearance.Spacing.xs)
            }
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleKey(press, store: store, rows: rows)
            }
            .accessibilityLabel("Structure of \(root.title)")
            .onChange(of: store.selectedID) { _, id in
                if let id, isFocused { proxy.scrollTo(id) }
            }
            .ideSpeaksSelection(store.selectedID, isListFocused: isFocused) { id in rows.first { $0.id == id }?.node.title }
        }
    }

    private func handleKey(
        _ press: KeyPress,
        store: IDEStructureStore,
        rows: [IDEStructureStore.Row]
    ) -> KeyPress.Result {
        switch press.key {
        case .return:
            typeahead.reset()
            if let id = store.selectedID, let node = store.node(withID: id) {
                workspace.structure.selectNode(node)
            }
            return .handled
        case .downArrow:
            typeahead.reset()
            store.moveSelection(by: 1)
            return .handled
        case .upArrow:
            typeahead.reset()
            store.moveSelection(by: -1)
            return .handled
        case .rightArrow:
            typeahead.reset()
            if let id = store.selectedID, let row = rows.first(where: { $0.id == id }), !row.isExpanded {
                store.toggle(row.node)
            }
            return .handled
        case .leftArrow:
            typeahead.reset()
            if let id = store.selectedID, let row = rows.first(where: { $0.id == id }), row.isExpanded {
                store.toggle(row.node)
            }
            return .handled
        case .escape:
            typeahead.reset()
            workspace.focusActiveEditor()
            return .handled
        default:
            guard let character = IDEListTypeahead.character(from: press) else { return .ignored }
            if let id = IDEListTypeahead.match(
                query: typeahead.typed(character),
                in: rows.map(\.id),
                selected: store.selectedID,
                title: { id in rows.first { $0.id == id }?.node.title ?? "" }
            ) {
                store.select(id)
            }
            return .handled
        }
    }

    private func emptyState(_ text: String) -> some View {
        VStack(spacing: IDEAppearance.Spacing.xs) {
            Image(systemName: "list.bullet.indent")
                .font(.system(size: IDEAppearance.IconSize.emptyStateGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(text)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.escape) {
            workspace.focusActiveEditor()
            return .handled
        }
        .accessibilityElement(children: .combine)
    }
}

private struct IDEStructureRowView: View {
    let row: IDEStructureStore.Row
    let isSelected: Bool
    let onToggle: () -> Void
    let onSelect: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: IDEAppearance.Spacing.snug) {
                Color.clear.frame(width: CGFloat(row.depth) * 14, height: 1)
                Button(action: onToggle) {
                    IDEDisclosureChevron(isExpanded: row.isExpanded)
                        .opacity(row.canExpand ? 1 : 0)
                }
                .buttonStyle(.plain)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .disabled(!row.canExpand)
                .accessibilityLabel(row.isExpanded ? "Collapse" : "Expand")

                Image(systemName: kindSymbol)
                    .font(.system(size: IDEAppearance.IconSize.rowGlyph))
                    .foregroundStyle(kindTint)
                    .frame(width: 14)

                Text(row.node.title)
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.tight)
            .background(background)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.node.title)
        .accessibilityValue(row.canExpand ? (row.isExpanded ? "Expanded" : "Collapsed") : "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onSelect)
        .accessibilityAction(named: row.isExpanded ? "Collapse" : "Expand") {
            if row.canExpand { onToggle() }
        }
    }

    private var background: some View {
        Group {
            if isSelected {
                IDEAppearance.ColorToken.tabActive
            } else if isHovering {
                IDEAppearance.ColorToken.controlHover
            } else {
                Color.clear
            }
        }
    }

    private var kindSymbol: String { row.node.kind.iconSystemName }

    private var kindTint: Color { Color(nsColor: row.node.kind.iconTint) }
}

#Preview {
    IDEStructurePanel()
        .environment({
            let workspace = IDEWorkspace()
            workspace.structure.store.show(
                root: StructureNode(
                    id: "type-0",
                    title: "Outer<T>",
                    kind: .type,
                    nameRange: 0..<5,
                    bodyRange: 0..<100,
                    children: [
                        StructureNode(
                            id: "field-10",
                            title: "field: int",
                            kind: .field,
                            nameRange: 10..<15,
                            bodyRange: 10..<20
                        ),
                        StructureNode(
                            id: "method-30",
                            title: "top()",
                            kind: .method,
                            nameRange: 30..<33,
                            bodyRange: 30..<50
                        )
                    ]
                ),
                selectedID: "field-10"
            )
            return workspace
        }())
        .frame(width: 220, height: 320)
        .preferredColorScheme(IDEAppearance.preferredColorScheme)
}
