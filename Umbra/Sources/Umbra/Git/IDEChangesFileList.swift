import AppKit
import GitIntelligence
import SwiftUI
import UniformTypeIdentifiers

/// The Changes file list. Its body does not read `commitMessage`. The parent passes the snapshot
/// the list paints, and `EquatableView` skips this body when a commit-field edit leaves that
/// snapshot unchanged.
struct IDEChangesFileList: View, Equatable {
    @Environment(IDEWorkspace.self) private var workspace
    var gitStatus: IDEGitStatusModel
    /// Sendable snapshot fields. Equality is nonisolated so `EquatableView` can skip this body
    /// without crossing the main actor.
    nonisolated let changes: [IDEGitChange]
    nonisolated let selectedChanges: Set<IDEGitListedChange>
    nonisolated let selectedChange: IDEGitListedChange?
    /// Compared so a refresh-state change updates the list. The rows themselves paint `changes`.
    nonisolated let refreshState: GitRefreshState
    /// Compared so a busy change updates the list. Row actions still call the model directly.
    nonisolated let isBusy: Bool
    nonisolated let listIsFocused: Bool
    var isListFocused: FocusState<Bool>.Binding
    var messageFocused: FocusState<Bool>.Binding
    /// The Git workspace always shows Staged and Unstaged, so a file can be dragged into an empty one.
    nonisolated var showsEmptySections = false

    @State private var dropTarget: IDEGitChangeSection?
    @State private var typeahead = IDETypeaheadBuffer()
    @State private var scrollToken: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.changes == rhs.changes
            && lhs.selectedChanges == rhs.selectedChanges
            && lhs.selectedChange == rhs.selectedChange
            && lhs.refreshState == rhs.refreshState
            && lhs.isBusy == rhs.isBusy
            && lhs.listIsFocused == rhs.listIsFocused
            && lhs.showsEmptySections == rhs.showsEmptySections
    }

    var body: some View {
        let conflicted = conflictedChanges
        let staged = stagedChanges
        let unstaged = unstagedChanges
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                    if !conflicted.isEmpty {
                        sectionHeader("Conflicts", count: conflicted.count, section: nil)
                        ForEach(conflicted) { change in
                            IDEConflictRow(
                                change: change,
                                isSelected: selectedChanges.contains(IDEGitListedChange(section: .conflict, path: change.path)),
                                showsFocus: listIsFocused && selectedChange == IDEGitListedChange(section: .conflict, path: change.path),
                                onSelect: {
                                    let row = IDEGitListedChange(section: .conflict, path: change.path)
                                    isListFocused.wrappedValue = true
                                    scrollToken = row.scrollID
                                    select(change, section: .conflict, in: conflicted)
                                },
                                onMerge: { workspace.openMergeTool(forPath: change.path) },
                                onTakeYours: { gitStatus.resolve(paths: [change.path], taking: .ours) },
                                onTakeTheirs: { gitStatus.resolve(paths: [change.path], taking: .theirs) },
                                onOpenFile: { Task { await workspace.openDocument(from: URL(fileURLWithPath: change.path)) } }
                            )
                            .id(IDEGitChangeListIdentity.id(section: .conflict, path: change.path))
                        }
                    }
                    if staged.isEmpty && unstaged.isEmpty && conflicted.isEmpty && !showsEmptySections {
                        IDEEmptyState(symbol: "checkmark.circle", title: "No changes")
                    } else {
                        if !staged.isEmpty || showsEmptySections {
                            sectionHeader("Staged Changes", count: staged.count, section: .staged)
                            if staged.isEmpty { emptySectionHint("Drag files here to stage them", section: .staged) }
                            ForEach(staged) { change in
                                IDESourceControlChangeRow(
                                    change: change,
                                    section: .staged,
                                    isSelected: selectedChanges.contains(IDEGitListedChange(section: .staged, path: change.path)),
                                    showsFocus: listIsFocused && selectedChange == IDEGitListedChange(section: .staged, path: change.path),
                                    showsStage: false,
                                    onSelect: {
                                        let row = IDEGitListedChange(section: .staged, path: change.path)
                                        isListFocused.wrappedValue = true
                                        scrollToken = row.scrollID
                                        select(change, section: .staged, in: staged)
                                    },
                                    onOpen: { workspace.diffs.openChangeDiff(path: change.path, staged: true) },
                                    onOpenFile: { Task { await workspace.openDocument(from: URL(fileURLWithPath: change.path)) } },
                                    onStage: {},
                                    onUnstage: { gitStatus.unstage(paths: actionPaths(from: change, section: .staged)) },
                                    onRevert: { revert(from: change, section: .staged) }
                                )
                                .onDrag { dragProvider(for: change, section: .staged) }
                                .modifier(SectionDrop(list: self, section: .staged))
                                .id(IDEGitChangeListIdentity.id(section: .staged, path: change.path))
                            }
                        }
                        if !unstaged.isEmpty || showsEmptySections {
                            sectionHeader("Unstaged Changes", count: unstaged.count, section: .unstaged)
                            if unstaged.isEmpty { emptySectionHint(conflicted.isEmpty && staged.isEmpty ? "No changes" : "Everything is staged", section: .unstaged) }
                            ForEach(unstaged) { change in
                                IDESourceControlChangeRow(
                                    change: change,
                                    section: .unstaged,
                                    isSelected: selectedChanges.contains(IDEGitListedChange(section: .unstaged, path: change.path)),
                                    showsFocus: listIsFocused && selectedChange == IDEGitListedChange(section: .unstaged, path: change.path),
                                    showsStage: true,
                                    onSelect: {
                                        let row = IDEGitListedChange(section: .unstaged, path: change.path)
                                        isListFocused.wrappedValue = true
                                        scrollToken = row.scrollID
                                        select(change, section: .unstaged, in: unstaged)
                                    },
                                    onOpen: { workspace.diffs.openChangeDiff(path: change.path, staged: false) },
                                    onOpenFile: { Task { await workspace.openDocument(from: URL(fileURLWithPath: change.path)) } },
                                    onStage: { gitStatus.stage(paths: actionPaths(from: change, section: .unstaged)) },
                                    onUnstage: {},
                                    onRevert: { revert(from: change, section: .unstaged) }
                                )
                                .onDrag { dragProvider(for: change, section: .unstaged) }
                                .modifier(SectionDrop(list: self, section: .unstaged))
                                .id(IDEGitChangeListIdentity.id(section: .unstaged, path: change.path))
                            }
                        }
                    }
                }
                .padding(.vertical, IDEAppearance.Spacing.sm)
            }
            .focusable()
            .focused(isListFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleListKey(press)
            }
            .ideSpeaksSelection(selectedChange, isListFocused: isListFocused.wrappedValue) { row in
                changes.first { $0.path == row.path }.map {
                    IDEGitChangePresentation.make(entry: $0.statusEntry(), side: row.section == .staged ? .index : .worktree)
                        .accessibilityLabel(path: $0.relativePath, section: row.section)
                }
            }
            .onChange(of: selectedChange) { _, row in
                guard let row else { return }
                proxy.scrollTo(row.scrollID)
            }
            .onChange(of: scrollToken) { _, token in
                if let token { proxy.scrollTo(token) }
            }
        }
    }

    /// Conflicts, then staged, then unstaged — the order the list paints.
    private var visibleRows: [IDEGitListedChange] {
        IDEGitChangeRows.listed(in: changes)
    }

    private var conflictedChanges: [IDEGitChange] {
        changes.filter { $0.staged == .conflicted || $0.unstaged == .conflicted }
    }

    private var stagedChanges: [IDEGitChange] {
        changes.filter { $0.staged != nil && $0.staged != .conflicted }
    }

    private var unstagedChanges: [IDEGitChange] {
        changes.filter { $0.unstaged != nil && $0.unstaged != .conflicted }
    }

    private func handleListKey(_ press: KeyPress) -> KeyPress.Result {
        let rows = visibleRows
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            let delta = press.key == .downArrow ? 1 : -1
            guard let next = IDEListNeighbor.move(gitStatus.selectedChange, in: rows, by: delta) else {
                return .handled
            }
            isListFocused.wrappedValue = true
            scrollToken = next.scrollID
            if press.modifiers.contains(.shift) {
                gitStatus.extendChangeSelection(to: next, in: rows)
            } else {
                gitStatus.selectChange(row: next)
            }
            return .handled
        case .return:
            typeahead.reset()
            activateSelectedChange()
            return .handled
        case .escape:
            typeahead.reset()
            messageFocused.wrappedValue = true
            workspace.isChangesListFocused = false
            return .handled
        default:
            // The Save menu consumes ⌘S before this view when that menu item is installed.
            // This runs only when no menu equivalent takes the key. ⌘U is not a menu key.
            if let action = IDEGitListShortcut.action(characters: press.characters, modifiers: press.modifiers) {
                typeahead.reset()
                switch action {
                case .stage: workspace.stageSelectedChanges()
                case .unstage: workspace.unstageSelectedChanges()
                }
                return .handled
            }
            guard let character = IDEListTypeahead.character(from: press) else { return .ignored }
            if let row = IDEListTypeahead.match(
                query: typeahead.typed(character),
                in: rows,
                selected: gitStatus.selectedChange,
                title: { ($0.path as NSString).lastPathComponent }
            ) {
                gitStatus.selectChange(row: row)
                scrollToken = row.scrollID
            }
            return .handled
        }
    }

    private func activateSelectedChange() {
        guard let row = gitStatus.selectedChange,
              let change = changes.first(where: { $0.path == row.path }) else { return }
        if row.section == .conflict || change.unstaged == .conflicted || change.staged == .conflicted {
            workspace.openMergeTool(forPath: row.path)
        } else {
            workspace.diffs.openChangeDiff(path: row.path, staged: row.section == .staged)
        }
    }

    /// Plain click selects one row, ⌘-click toggles it, ⇧-click extends inside this section.
    private func select(_ change: IDEGitChange, section: IDEGitChangeSection, in visible: [IDEGitChange]) {
        let row = IDEGitListedChange(section: section, path: change.path)
        let rows = visible.map { IDEGitListedChange(section: section, path: $0.path) }
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            gitStatus.toggleChangeSelection(row: row)
        } else if flags.contains(.shift) {
            gitStatus.extendChangeSelection(to: row, in: rows)
        } else {
            gitStatus.selectChange(row: row)
        }
    }

    /// The context menu acts on the whole selection when this row is part of it, else on that row.
    private func actionPaths(from change: IDEGitChange, section: IDEGitChangeSection) -> [String] {
        let row = IDEGitListedChange(section: section, path: change.path)
        guard selectedChanges.contains(row) else { return [change.path] }
        var seen = Set<String>()
        return IDEGitChangeRows.listed(in: changes).compactMap { listed in
            guard selectedChanges.contains(listed), seen.insert(listed.path).inserted else { return nil }
            return listed.path
        }
    }

    private func revert(from change: IDEGitChange, section: IDEGitChangeSection) {
        workspace.revertChanges(actionPaths(from: change, section: section))
    }

    private func sectionHeader(_ title: String, count: Int, section: IDEGitChangeSection?) -> some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Text(title)
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
            Spacer(minLength: 0)
            Text(count, format: .number)
                .font(IDEAppearance.Typography.tabLabel.monospacedDigit())
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.top, IDEAppearance.Spacing.sm)
        .padding(.bottom, IDEAppearance.Spacing.xs)
        .background(dropTarget != nil && dropTarget == section ? IDEAppearance.ColorToken.accent.opacity(0.18) : Color.clear)
        .modifier(SectionDrop(list: self, section: section))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func emptySectionHint(_ text: String, section: IDEGitChangeSection) -> some View {
        Text(text)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, IDEAppearance.Spacing.md)
            .padding(.vertical, IDEAppearance.Spacing.sm)
            .background(dropTarget == section ? IDEAppearance.ColorToken.accent.opacity(0.18) : Color.clear)
            .modifier(SectionDrop(list: self, section: section))
    }

    // MARK: Drag and drop

    /// The row is dragged as its file URL, so dropping it on the editor opens the file; the whole
    /// selection it belongs to travels in `IDEGitChangeDrag`.
    private func dragProvider(for change: IDEGitChange, section: IDEGitChangeSection) -> NSItemProvider {
        IDEGitChangeDrag.shared.begin(from: section, paths: actionPaths(from: change, section: section))
        return NSItemProvider(object: URL(fileURLWithPath: change.path) as NSURL)
    }

    private func drop(_ providers: [NSItemProvider], onto section: IDEGitChangeSection) -> Bool {
        let providers = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        nonisolated(unsafe) var paths: [String] = []
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                defer { group.leave() }
                let url: URL? = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? (item as? URL)
                if let url { lock.lock(); paths.append(url.path); lock.unlock() }
            }
        }
        let status = gitStatus
        let current = changes
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                let drag = IDEGitChangeDrag.shared
                let targets = drag.targets(dropped: paths, onto: section, changes: current)
                drag.end()
                guard !targets.isEmpty else { return }
                if section == .staged { status.stage(paths: targets) } else { status.unstage(paths: targets) }
            }
        }
        return true
    }

    /// Makes a header, row or hint a place to drop changed files onto.
    private struct SectionDrop: ViewModifier {
        let list: IDEChangesFileList
        let section: IDEGitChangeSection?

        func body(content: Content) -> some View {
            if let section, section != .conflict {
                content.onDrop(of: [.fileURL], isTargeted: Binding(
                    get: { list.dropTarget == section },
                    set: { targeted in
                        if targeted { list.dropTarget = section } else if list.dropTarget == section { list.dropTarget = nil }
                    }
                )) { providers in list.drop(providers, onto: section) }
            } else {
                content
            }
        }
    }
}
