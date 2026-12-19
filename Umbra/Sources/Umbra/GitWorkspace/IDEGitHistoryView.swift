import SwiftUI

/// The history destination: a search and branch filter above the commit table, and a line under it that
/// says what is loaded.
struct IDEGitHistoryView: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }
    private var history: IDEGitHistoryStore { controller.history }
    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitHistoryView")
        VStack(spacing: 0) {
            filterBar
            Divider().overlay(IDEAppearance.ColorToken.border)
            content
            Divider().overlay(IDEAppearance.ColorToken.border)
            footer
        }
        .onAppear {
            applyFilters()
            history.setWorkingTreeChanges(gitStatus.changes.count)
            history.reload()
        }
        // History reloads for ref changes only; a save or a stage moves the status, not the graph.
        .onChange(of: gitStatus.refsGeneration) { _, _ in history.reload() }
        .onChange(of: gitStatus.changes.count) { _, count in history.setWorkingTreeChanges(count) }
        .onChange(of: controller.searchText) { _, _ in applyFilters() }
        .onChange(of: controller.branchFilter) { _, _ in applyFilters() }
        .onChange(of: controller.authorFilter) { _, _ in applyFilters() }
    }

    private func applyFilters() {
        var filter = history.filter
        filter.search = controller.searchText
        filter.branch = controller.branchFilter
        filter.author = controller.authorFilter
        history.filter = filter
    }

    // MARK: - Pieces

    private var filterBar: some View {
        @Bindable var controller = controller
        return HStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(IDEAppearance.ColorToken.muted)
            TextField("Search message, author or hash", text: $controller.searchText)
                .textFieldStyle(.plain)
                .font(IDEAppearance.Typography.body)
                .accessibilityLabel("Search commits")
            if !controller.searchText.isEmpty {
                Button { controller.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .accessibilityLabel("Clear search")
            }
            Menu {
                Button("All Branches") { controller.branchFilter = nil }
                Divider()
                ForEach(gitStatus.branchInfos, id: \.name) { branch in
                    Button(branch.name) { controller.branchFilter = branch.name }
                }
            } label: {
                Label(controller.branchFilter ?? "All Branches", systemImage: "arrow.triangle.branch")
                    .font(IDEAppearance.Typography.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Menu {
                Button("All Authors") { controller.authorFilter = nil }
                Divider()
                ForEach(gitStatus.authors, id: \.self) { author in
                    Button(author) { controller.authorFilter = author }
                }
            } label: {
                Label(controller.authorFilter ?? "All Authors", systemImage: "person")
                    .font(IDEAppearance.Typography.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(height: 36)
    }

    @ViewBuilder
    private var content: some View {
        if let failure = history.failure, history.rows.isEmpty {
            placeholder(failure)
        } else if history.rows.isEmpty, !history.isLoading {
            placeholder(history.isFiltered ? "No commits match." : "No commits yet.")
        } else {
            IDEGitGraphTableView(
                revision: history.revision,
                store: history,
                selection: controller.selectedCommitHashes,
                primary: controller.selectedCommitHash,
                actions: actions,
                scrollRequest: controller.scrollRequest
            )
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(IDEAppearance.Typography.body)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            if history.isLoading { ProgressView().controlSize(.small) }
            Text(footerText)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Spacer()
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(height: 24)
    }

    private var footerText: String {
        let count = history.loadedCommitCount
        if history.isFiltered {
            return history.isTruncated ? "First \(count) matches" : "\(count) \(count == 1 ? "match" : "matches")"
        }
        return history.isComplete ? "\(count) commits" : "\(count) commits loaded"
    }

    private var actions: IDEGitGraphTableActions {
        IDEGitGraphTableActions(
            select: { ids, primary in
                controller.selectedCommitHashes = ids
                controller.select(commit: primary, replacingSelection: false)
            },
            needsMore: { history.loadMore() },
            menu: { ids, clicked in
                IDEGitLogMenu.menu(ids: ids, clicked: clicked, controller: controller, gitStatus: gitStatus)
            },
            open: { id in controller.reveal(id) },
            revealRef: { ref in
                if let hash = controller.history.rows.first(where: { $0.commit?.refs.contains(ref) == true })?.id {
                    controller.reveal(hash)
                }
            },
            canDrop: { operand, target in IDEGitDropPerformer.accepts(operand, onto: target) },
            drop: { operand, target in IDEGitDropPerformer.perform(operand, onto: target, gitStatus: gitStatus) }
        )
    }
}
