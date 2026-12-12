import SwiftUI

struct IDESidebarPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @Bindable private var preferences = IDEPreferences.shared
    @State private var isSearchPresented = false
    @State private var searchQuery = ""
    @State private var collapsedWhileFiltering: Set<String> = []
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Spacer(minLength: 0)

                if workspace.project.rootNode != nil {
                    IDEIconButton(
                        systemImage: "doc.badge.plus",
                        help: "New File",
                        action: { workspace.createExplorerFile() }
                    )
                    IDEIconButton(
                        systemImage: "folder.badge.plus",
                        help: "New Folder",
                        action: { workspace.createExplorerFolder() }
                    )
                    IDEIconButton(
                        systemImage: "scope",
                        help: "Select Opened File",
                        action: { workspace.revealActiveFileInExplorer() }
                    )
                    .disabled(workspace.workbench.activePane.selectedDocument?.url == nil)
                    IDEIconButton(
                        systemImage: "rectangle.expand.vertical",
                        help: "Expand All",
                        action: expandAll
                    )
                    IDEIconButton(
                        systemImage: "rectangle.compress.vertical",
                        help: "Collapse All",
                        action: collapseAll
                    )
                }

                IDEIconMenu(systemImage: "ellipsis", help: "Explorer Options") {
                    IDEExplorerOptionsMenu(preferences: preferences)
                }

                IDEIconButton(
                    systemImage: "magnifyingglass",
                    help: isSearchPresented ? "Hide Search" : "Search",
                    isActive: isSearchPresented,
                    action: toggleSearch
                )
            }
            .padding(.horizontal, IDEAppearance.Spacing.xs)
            .frame(height: IDEAppearance.Spacing.iconButton + 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                IDEExplorerOptionsMenu(preferences: preferences)
            }

            if isSearchPresented {
                IDEExplorerSearchField(query: $searchQuery, isFocused: $isSearchFocused, onDismiss: handleSearchEscape)
                    .padding(.horizontal, IDEAppearance.Spacing.sm)
                    .padding(.bottom, IDEAppearance.Spacing.sm)
                    .ideTransition(.opacity.combined(with: .move(edge: .top)))
            }

            IDEFileTreeView(
                project: workspace.project,
                onOpenFile: { url in
                    Task { await workspace.openDocument(from: url) }
                },
                flattenPackages: preferences.flattenJavaPackages,
                javaSourceRootPaths: workspace.gradle.sourceRootPaths,
                sortOrder: preferences.explorerSortOrder,
                foldersOnTop: preferences.explorerFoldersOnTop,
                showExcludedFiles: preferences.explorerShowExcludedFiles,
                compactMiddlePackages: preferences.explorerCompactMiddlePackages,
                nameFilter: searchQuery,
                gitStatus: workspace.gitStatus,
                openPaths: workspace.openDocumentPaths,
                unsavedPaths: workspace.preferences.markModifiedTabs ? workspace.unsavedPaths : [],
                actions: IDEFileTreeActions(
                    newItem: { workspace.createExplorerItem(in: $0, isDirectory: $1) },
                    beginRename: { workspace.beginExplorerRename($0) },
                    commitRename: { workspace.commitExplorerRename(of: $0, to: $1) },
                    cancelRename: { workspace.cancelExplorerRename() },
                    duplicate: { workspace.duplicateExplorerItem($0) },
                    trash: { workspace.trashExplorerItem($0) },
                    copyPathReference: { workspace.showCopyReferencePopup(for: $0) },
                    findInFiles: { workspace.showFindInFiles(in: $0) },
                    showHistory: { workspace.showLocalHistory(for: $0) },
                    openOnWeb: { workspace.openFileOnWeb($0, copy: $1) },
                    addToIgnoreFile: { workspace.addToIgnoreFile([$0], target: $1 ? .localExclude : .nearest) },
                    showClassDiagram: { workspace.diagrams.showClassDiagram(forExplorerItem: $0) },
                    inspectCode: { workspace.inspectCode(forExplorerItem: $0) },
                    setExcluded: { workspace.setExcluded($1, folder: $0) }
                ),
                externalLibraries: preferences.explorerShowExternalLibraries || workspace.externalLibraries.hasOpenedArchives
                    ? workspace.externalLibraries : nil,
                onOpenLibraryItem: { workspace.openExternalLibraryItem($0) },
                onCopyLibraryName: { workspace.copyExternalLibraryItemName($0) },
                showsProjectLibraries: preferences.explorerShowExternalLibraries,
                onCloseArchive: { workspace.closeArchive($0) },
                onOpenArchiveAsHex: { workspace.openArchiveAsHex($0) },
                onClearFilter: { searchQuery = "" },
                onOpenFolder: { workspace.openFolder() },
                collapsedWhileFiltering: $collapsedWhileFiltering,
                focusRequestID: workspace.sidebar.sidebarFocusRequestID,
                consumeFocus: { workspace.sidebar.consumeSidebarFocusIfNeeded(for: .explorer) },
                onEscape: { workspace.focusActiveEditor() }
            )
        }
        .onChange(of: workspace.project.revealRequest) { _, request in
            // A filter would hide the revealed row.
            if request?.centered == true, !searchQuery.isEmpty { searchQuery.removeAll() }
        }
        .onChange(of: searchQuery) { _, _ in
            collapsedWhileFiltering.removeAll()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(IDEAppearance.ColorToken.panel)
    }

    private func toggleSearch() {
        if isSearchPresented {
            dismissSearch()
        } else {
            IDEAppearance.Motion.animate(IDEAppearance.Motion.standard) {
                isSearchPresented = true
            }
        }
    }

    private func dismissSearch() {
        guard isSearchPresented else { return }
        IDEAppearance.Motion.animate(IDEAppearance.Motion.standard) {
            isSearchPresented = false
            searchQuery.removeAll()
        }
        isSearchFocused = false
        workspace.sidebar.requestSidebarFocus()
    }

    /// First Escape clears the query; an empty field closes the filter and returns to the tree.
    private func handleSearchEscape() {
        if IDEExplorerFilterEscape.shouldClearQuery(searchQuery) {
            searchQuery.removeAll()
            isSearchFocused = true
            return
        }
        dismissSearch()
    }

    private func expandAll() {
        workspace.project.expandAll()
        collapsedWhileFiltering.removeAll()
    }

    private func collapseAll() {
        workspace.project.collapseAll()
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        collapsedWhileFiltering = needle.isEmpty ? [] : workspace.project.allDirectoryPaths()
    }
}

/// The Explorer's view options (IntelliJ's Project tool window gear menu), shared by the header's
/// ⋯ menu and its context menu.
struct IDEExplorerOptionsMenu: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        Section("Appearance") {
            Toggle("Flatten Packages", isOn: $preferences.flattenJavaPackages)
            Toggle("Hide Empty Middle Packages", isOn: $preferences.explorerCompactMiddlePackages)
                .disabled(preferences.flattenJavaPackages)
            Toggle("Show Excluded Files", isOn: $preferences.explorerShowExcludedFiles)
            Toggle("Show External Libraries", isOn: $preferences.explorerShowExternalLibraries)
        }
        Section("Sort") {
            Picker("Sort", selection: $preferences.explorerSortOrder) {
                ForEach(IDEExplorerSortOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Toggle("Folders Always on Top", isOn: $preferences.explorerFoldersOnTop)
        }
        Section("Behavior") {
            Toggle("Always Select Opened File", isOn: $preferences.explorerAutoReveal)
            Toggle("Reveal Reselected Files", isOn: $preferences.explorerRevealReselectedFiles)
        }
    }
}

/// Escape in the Explorer filter: a non-empty query clears first; an empty field closes the filter.
enum IDEExplorerFilterEscape {
    static func shouldClearQuery(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct IDEExplorerSearchField: View {
    @Binding var query: String
    var isFocused: FocusState<Bool>.Binding
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: IDEAppearance.IconSize.rowGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .accessibilityHidden(true)

            TextField("Search files", text: $query)
                .textFieldStyle(.plain)
                .font(IDEAppearance.Typography.tabLabel)
                .focused(isFocused)
                .onKeyPress(.escape) {
                    onDismiss()
                    return .handled
                }

            if !query.isEmpty {
                Button {
                    query.removeAll()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: IDEAppearance.IconSize.rowGlyph))
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .frame(height: 24)
        .background(IDEAppearance.ColorToken.editor)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                .strokeBorder(
                    isFocused.wrappedValue ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.border,
                    lineWidth: 1
                )
        }
        .task { isFocused.wrappedValue = true }
    }
}

#Preview {
    IDESidebarPanel()
        .environment({
            let workspace = IDEWorkspace()
            workspace.project.setRoot(IDEDevelopmentPaths.sourceRoot)
            return workspace
        }())
        .frame(width: 240, height: 480)
        .preferredColorScheme(IDEAppearance.preferredColorScheme)
}
