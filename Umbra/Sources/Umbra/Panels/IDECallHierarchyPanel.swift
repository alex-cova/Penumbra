import EditorIntelligence
import Observation
import SwiftUI

@MainActor
@Observable
final class IDECallHierarchyStore {
    enum Direction: String, CaseIterable, Identifiable {
        case callers = "Callers"
        case callees = "Callees"
        var id: String { rawValue }
    }

    struct Row: Identifiable {
        let node: HierarchyItem
        let depth: Int
        let isExpanded: Bool
        let isLoading: Bool
        let canExpand: Bool
        var id: String { node.id }
    }

    typealias Loader = @MainActor (HierarchyItem, Direction, HierarchyScope, URL?) async -> [HierarchyItem]

    private(set) var root: HierarchyItem?
    private(set) var message: String?
    private(set) var direction: Direction = .callers
    /// Which sources the callers are searched in.
    private(set) var scope: HierarchyScope = .all
    /// The language the hierarchy was asked for; its nodes go back to that language's provider.
    private(set) var languageIdentifier: String?
    private(set) var file: URL?
    var selectedID: String?

    @ObservationIgnored var loader: Loader?
    private var children: [String: [HierarchyItem]] = [:]
    private var expanded: Set<String> = []
    private var loading: Set<String> = []
    private var generation = 0

    var hasContent: Bool { root != nil || message != nil }

    var rows: [Row] {
        guard let root else { return [] }
        var result: [Row] = []
        appendRows(for: root, depth: 0, into: &result)
        return result
    }

    func show(root: HierarchyItem, file: URL?, languageIdentifier: String? = nil) {
        generation += 1
        self.languageIdentifier = languageIdentifier
        self.root = root
        message = nil
        self.file = file
        selectedID = root.id
        children = [:]
        expanded = []
        loading = []
    }

    func show(message: String) {
        generation += 1
        root = nil
        self.message = message
        file = nil
        selectedID = nil
        children = [:]
        expanded = []
        loading = []
    }

    func clear() {
        generation += 1
        root = nil
        message = nil
        file = nil
        selectedID = nil
        children = [:]
        expanded = []
        loading = []
    }

    func setDirection(_ direction: Direction) {
        guard self.direction != direction else { return }
        self.direction = direction
        children = [:]
        expanded = []
        loading = []
        generation += 1
    }

    func setScope(_ newScope: HierarchyScope) {
        guard newScope != scope else { return }
        scope = newScope
        guard let root else { return }
        children = [:]
        expanded = []
        loading = []
        generation += 1
        toggle(root)
    }

    /// A copy of what the tab shows now, with its own expansion state, for Pin Tab.
    func copy() -> IDECallHierarchyStore {
        let copy = IDECallHierarchyStore()
        copy.root = root
        copy.message = message
        copy.direction = direction
        copy.scope = scope
        copy.languageIdentifier = languageIdentifier
        copy.file = file
        copy.loader = loader
        copy.children = children
        copy.expanded = expanded
        copy.selectedID = selectedID
        return copy
    }

    func node(withID id: String) -> HierarchyItem? {
        rows.first { $0.id == id }?.node
    }

    func moveSelection(by delta: Int) {
        let visible = rows
        guard !visible.isEmpty else { return }
        let current = visible.firstIndex { $0.id == selectedID } ?? -1
        selectedID = visible[min(max(0, current + delta), visible.count - 1)].id
    }

    func toggle(_ node: HierarchyItem) {
        if expanded.contains(node.id) {
            expanded.remove(node.id)
            return
        }
        expanded.insert(node.id)
        guard children[node.id] == nil, !loading.contains(node.id) else { return }
        loading.insert(node.id)
        let token = generation
        guard let loader else { return }
        let direction = direction
        let scope = scope
        let file = file
        Task { [weak self] in
            let loaded = await loader(node, direction, scope, file)
            guard let self, self.generation == token else { return }
            self.children[node.id] = loaded
            self.loading.remove(node.id)
        }
    }

    private func appendRows(for node: HierarchyItem, depth: Int, into rows: inout [Row]) {
        let childList = children[node.id]
        let isExpanded = expanded.contains(node.id)
        let isLoading = loading.contains(node.id)
        let canExpand = childList.map { !$0.isEmpty } ?? true
        rows.append(Row(node: node, depth: depth, isExpanded: isExpanded, isLoading: isLoading, canExpand: canExpand))
        if isExpanded, let childList {
            for child in childList {
                appendRows(for: child, depth: depth + 1, into: &rows)
            }
        }
    }
}

struct IDECallHierarchyPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isFocused: Bool

    var body: some View {
        let store = workspace.hierarchies.visibleCallHierarchy
        VStack(spacing: 0) {
            if !workspace.hierarchies.callPins.isEmpty {
                IDEHierarchyPinStrip(
                    pins: workspace.hierarchies.callPins.pins.map { ($0.id, $0.title) },
                    selected: workspace.hierarchies.callPins.selectedID,
                    onSelect: { workspace.hierarchies.callPins.selectedID = $0 },
                    onUnpin: { workspace.hierarchies.unpinCallHierarchy($0) }
                )
                Divider()
            }
            if let root = store.root {
                header(store, root: root)
                Divider()
                tree(store)
            } else {
                emptyState(store.message ?? "Place the caret in a method and open Call Hierarchy")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ideBottomTabFocus(on: $isFocused)
    }

    private func header(_ store: IDECallHierarchyStore, root: HierarchyItem) -> some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Picker("Direction", selection: Binding(
                get: { store.direction },
                set: { store.setDirection($0) }
            )) {
                ForEach(IDECallHierarchyStore.Direction.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            IDEHierarchyScopeMenu(scope: store.scope, isEnabled: store.direction == .callers) { store.setScope($0) }
            Text(root.name)
                .font(IDEAppearance.Typography.body.weight(.medium))
                .lineLimit(1)
            Spacer()
            IDEIconButton(
                systemImage: "pin",
                help: "Pin Tab: keep this hierarchy when the next one opens"
            ) {
                workspace.hierarchies.pinCallHierarchy()
            }
            IDEIconButton(systemImage: "xmark", help: "Close Hierarchy") {
                workspace.hierarchies.closeCallHierarchy()
            }
        }
        .ideIconButtonSize(.compact)
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    // swiftlint:disable:next function_body_length
    private func tree(_ store: IDECallHierarchyStore) -> some View {
        let rows = store.rows
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        HStack(spacing: IDEAppearance.Spacing.xs) {
                            Color.clear.frame(width: CGFloat(row.depth) * 14)
                            Button {
                                if row.canExpand { store.toggle(row.node) }
                            } label: {
                                Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                                    .opacity(row.canExpand ? 1 : 0.3)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(row.isExpanded ? "Collapse" : "Expand")
                            .frame(width: 12)
                            Text(row.node.name)
                                .font(IDEAppearance.Typography.body)
                                .foregroundStyle(store.selectedID == row.node.id
                                    ? IDEAppearance.ColorToken.accent
                                    : IDEAppearance.ColorToken.foreground)
                            Spacer()
                            if row.isLoading {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(.horizontal, IDEAppearance.Spacing.sm)
                        .padding(.vertical, IDEAppearance.Spacing.xxs)
                        .contentShape(Rectangle())
                        // Double-tap first, or the single tap consumes the click.
                        .onTapGesture(count: 2) { workspace.hierarchies.openCallHierarchyNode(row.node, in: store) }
                        .onTapGesture {
                            store.selectedID = row.node.id
                            isFocused = true
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(row.node.name)
                        .accessibilityValue(row.canExpand ? (row.isExpanded ? "Expanded" : "Collapsed") : "")
                        .accessibilityAddTraits(store.selectedID == row.node.id ? [.isButton, .isSelected] : .isButton)
                        .ideRowActions(
                            select: {
                                store.selectedID = row.node.id
                                isFocused = true
                            },
                            open: { workspace.hierarchies.openCallHierarchyNode(row.node, in: store) }
                        )
                        .id(row.id)
                    }
                }
            }
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleKey(press, store: store, rows: rows)
            }
            .onChange(of: store.selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .ideSpeaksSelection(store.selectedID, isListFocused: isFocused) { id in rows.first { $0.id == id }?.node.name }
        }
    }

    private func handleKey(
        _ press: KeyPress,
        store: IDECallHierarchyStore,
        rows: [IDECallHierarchyStore.Row]
    ) -> KeyPress.Result {
        switch press.key {
        case .return:
            typeahead.reset()
            if let id = store.selectedID, let node = store.node(withID: id) {
                workspace.hierarchies.openCallHierarchyNode(node, in: store)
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
            if let id = store.selectedID, let row = rows.first(where: { $0.id == id }), row.canExpand, !row.isExpanded {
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
                title: { id in rows.first { $0.id == id }?.node.name ?? "" }
            ) {
                store.selectedID = id
            }
            return .handled
        }
    }

    private func emptyState(_ message: String) -> some View {
        Text(message)
            .font(IDEAppearance.Typography.body)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .padding(IDEAppearance.Spacing.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct IDECallHierarchyTabItem: View {
    let title: String
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        IDEChromeTabItem(title: title, isSelected: isSelected, onSelect: onSelect) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } trailing: {
            EmptyView()
        }
    }
}
