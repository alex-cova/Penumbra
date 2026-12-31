import EditorIntelligence
import Observation
import SwiftUI

/// One usage kind's rows inside a file: IntelliJ's Find Usages groups a file's results by usage
/// type (calls, reads, writes, implementations, …) instead of one flat list.
struct IDEUsageGroup: Identifiable, Equatable {
    let kindLabel: String
    let usages: [Location]

    var id: String { kindLabel }

    /// A heading for the group; read and write access name the access, not the verb.
    var title: String {
        switch kindLabel {
        case "implementation": return "Implementations"
        case "call": return "Calls"
        case "method ref": return "Method references"
        case "new": return "Constructor calls"
        case "type": return "Type references"
        case "import": return "Imports"
        case "read": return "Read access"
        case "write": return "Write access"
        case "": return "Usages"
        default: return kindLabel.capitalized
        }
    }
}

/// One file's worth of usages in the Usages tab.
struct IDEUsageFile: Identifiable {
    let url: URL
    let usages: [Location]

    var id: URL { url }

    /// Usages grouped by kind, in the order each kind first appears in the file.
    var groups: [IDEUsageGroup] {
        var order: [String] = []
        var byKind: [String: [Location]] = [:]
        for usage in usages {
            let kind = usage.usage?.kindLabel ?? ""
            if byKind[kind] == nil { order.append(kind) }
            byKind[kind, default: []].append(usage)
        }
        return order.map { IDEUsageGroup(kindLabel: $0, usages: byKind[$0] ?? []) }
    }
}

/// What the Usages tab shows: the result of the last Find Usages, grouped by file.
@MainActor
@Observable
final class IDEUsagesStore {
    private(set) var files: [IDEUsageFile] = []
    private(set) var count = 0
    /// True from the moment a search starts until it finishes or is cancelled.
    private(set) var isSearching = false
    private(set) var hasContent = false
    @ObservationIgnored private var cancelSearch: (() -> Void)?

    func beginSearch(cancel: @escaping () -> Void) {
        cancelSearch = cancel
        isSearching = true
        hasContent = true
    }

    func finishSearch() {
        isSearching = false
        cancelSearch = nil
    }

    func cancel() {
        cancelSearch?()
        finishSearch()
    }

    func show(_ locations: [Location]) {
        var order: [URL] = []
        var grouped: [URL: [Location]] = [:]
        for location in locations {
            guard let url = location.url else { continue }
            if grouped[url] == nil { order.append(url) }
            grouped[url, default: []].append(location)
        }
        files = order.map { IDEUsageFile(url: $0, usages: grouped[$0] ?? []) }
        count = locations.count
        hasContent = true
    }

    func clear() {
        cancel()
        files = []
        count = 0
        hasContent = false
    }
}

/// The bottom panel's Usages tab: Find Usages results grouped by file, each row a source line with
/// the match emphasised, a kind badge, and a marker when the resolver could not pin the overload.
struct IDEUsagesPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var collapsedFiles: Set<URL> = []
    @State private var selectedLocationID: Location.ID?
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isListFocused: Bool

    var body: some View {
        let store = workspace.usages
        let flat = store.files.flatMap { file in
            collapsedFiles.contains(file.url) ? [] : file.groups.flatMap(\.usages)
        }
        Group {
            if store.files.isEmpty {
                IDEEmptyState(title: store.isSearching ? "Searching for usages…" : "No usages", isLoading: store.isSearching)
            } else {
                ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(store.files) { file in
                            fileHeader(file)
                            if !collapsedFiles.contains(file.url) {
                                ForEach(file.groups) { group in
                                    if file.groups.count > 1 {
                                        IDEUsageGroupHeader(title: group.title, count: group.usages.count)
                                    }
                                    ForEach(group.usages) { location in
                                        IDEUsageRowView(location: location, isSelected: selectedLocationID == location.id) {
                                            selectedLocationID = location.id
                                            isListFocused = true
                                            _ = workspace.openNavigationLocation(location)
                                        }
                                        .id(location.id)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, IDEAppearance.Spacing.xs)
                }
                .focusable()
                .focused($isListFocused)
                // On the list, not the tab: while the first search runs there is nothing to focus.
                .ideBottomTabFocus(on: $isListFocused)
                .onKeyPress(phases: [.down, .repeat]) { press in
                    handleListKey(press, flat: flat)
                }
                .ideSpeaksSelection(selectedLocationID, isListFocused: isListFocused) { id in flat.first { $0.id == id }.map(usageTypeaheadTitle) }
                .onChange(of: selectedLocationID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func handleListKey(_ press: KeyPress, flat: [Location]) -> KeyPress.Result {
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            guard !flat.isEmpty else { return .handled }
            let ids = flat.map(\.id)
            if let next = IDEListNeighbor.move(selectedLocationID, in: ids, by: press.key == .downArrow ? 1 : -1) {
                selectedLocationID = next
            }
            return .handled
        case .return:
            typeahead.reset()
            if let id = selectedLocationID, let location = flat.first(where: { $0.id == id }) {
                _ = workspace.openNavigationLocation(location)
            }
            return .handled
        case .escape:
            typeahead.reset()
            workspace.closeUsages()
            workspace.focusActiveEditor()
            return .handled
        default:
            guard let character = IDEListTypeahead.character(from: press) else { return .ignored }
            if let location = IDEListTypeahead.match(
                query: typeahead.typed(character),
                in: flat,
                selected: flat.first { $0.id == selectedLocationID },
                title: usageTypeaheadTitle
            ) {
                selectedLocationID = location.id
            }
            return .handled
        }
    }

    private func usageTypeaheadTitle(_ location: Location) -> String {
        let file = location.url?.lastPathComponent ?? ""
        let line = location.usage?.lineText ?? location.displayName
        return "\(file) \(line)"
    }

    private func fileHeader(_ file: IDEUsageFile) -> some View {
        let isCollapsed = collapsedFiles.contains(file.url)
        return IDEFileGroupHeader(
            name: file.url.lastPathComponent, directory: workspace.displayDirectory(of: file.url),
            count: file.usages.count, noun: "usages", isCollapsed: isCollapsed
        ) {
            if isCollapsed { collapsedFiles.remove(file.url) } else { collapsedFiles.insert(file.url) }
        }
    }
}

/// Section header between a file's usage kinds.
private struct IDEUsageGroupHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Text(title)
                .font(IDEAppearance.Typography.caption.weight(.semibold))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text("\(count)")
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Spacer(minLength: 0)
        }
        .padding(.leading, IDEAppearance.Spacing.xl)
        .padding(.trailing, IDEAppearance.Spacing.md)
        .padding(.top, IDEAppearance.Spacing.sm)
        .padding(.bottom, IDEAppearance.Spacing.hairline)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(count) \(count == 1 ? "usage" : "usages")")
    }
}

private struct IDEUsageRowView: View {
    let location: Location
    var isSelected = false
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: IDEAppearance.Spacing.sm) {
                Text("\((location.usage?.line ?? location.range.start.line) + 1)")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
                    .frame(minWidth: 36, alignment: .trailing)
                preview
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if location.usage?.isAmbiguous == true {
                    Text("?")
                        .font(IDEAppearance.Typography.monoSmall.weight(.bold))
                        .foregroundStyle(IDEAppearance.ColorToken.row(\.warning, isSelected: isSelected))
                        .help("Could not tell which overload or receiver this is; it may belong to a sibling")
                }
                if let kind = location.usage?.kindLabel {
                    Text(kind)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
                        .padding(.horizontal, IDEAppearance.Spacing.compact)
                        .padding(.vertical, IDEAppearance.Spacing.hairline)
                        .background(IDEAppearance.ColorToken.hoverWash)
                        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.selection, style: .continuous))
                }
            }
            .padding(.leading, IDEAppearance.Spacing.xl)
            .padding(.trailing, IDEAppearance.Spacing.md)
            .padding(.vertical, IDEAppearance.Spacing.tight)
            .background(IDERowFill(isSelected: isSelected, isHovering: isHovering))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Line \((location.usage?.line ?? 0) + 1): \(location.usage?.lineText ?? location.displayName)")
        .accessibilityValue(location.usage?.isAmbiguous == true ? "May belong to another overload" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The source line with leading whitespace trimmed and the matched identifier in bold.
    private var preview: Text {
        guard let usage = location.usage else { return Text(location.displayName).font(IDEAppearance.Typography.body) }
        let line = usage.lineText as NSString
        var lead = 0
        while lead < line.length, [32, 9].contains(line.character(at: lead)) { lead += 1 }
        let match = usage.matchRange
        guard match.location >= lead, NSMaxRange(match) <= line.length else {
            return Text(line.substring(from: lead)).font(IDEAppearance.Typography.body)
        }
        let before = line.substring(with: NSRange(location: lead, length: match.location - lead))
        let hit = line.substring(with: match)
        let after = line.substring(from: NSMaxRange(match))
        return Text("\(Text(before).foregroundStyle(IDEAppearance.ColorToken.muted))\(Text(hit).bold().foregroundStyle(IDEAppearance.ColorToken.accent))\(Text(after).foregroundStyle(IDEAppearance.ColorToken.muted))")
    }
}

/// Header controls shown while the Usages tab is selected: the count, and Cancel during a search.
struct IDEUsagesControls: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let store = workspace.usages
        HStack(spacing: IDEAppearance.Spacing.sm) {
            if store.isSearching {
                ProgressView().controlSize(.small)
                Button("Cancel") { store.cancel() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel search")
            } else {
                Text("\(store.count) usages")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                if store.count > 0 {
                    IDEIconButton(systemImage: "rectangle.stack", help: "Open Usages in Multibuffer (edit them in place)") {
                        workspace.openUsagesInMultiBuffer()
                    }
                }
            }
            IDEIconButton(systemImage: "xmark", help: "Close Usages") {
                workspace.closeUsages()
            }
        }
    }
}

/// Tab-strip item for the Usages tab.
struct IDEUsagesTabItem: View {
    let title: String
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        IDEChromeTabItem(title: title, isSelected: isSelected, onSelect: onSelect) {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } trailing: {
            EmptyView()
        }
    }
}
