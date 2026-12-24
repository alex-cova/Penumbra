import GitIntelligence
import SwiftUI

/// The workspace's left card: the destinations (History, Changes, Stashes, Worktrees) and the tree of
/// branches, remotes and tags. A click on a ref shows its commit in the graph, a double-click checks it out.
struct IDEGitWorkspaceSidebar: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }
    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }
    /// The row a drag is over, for its outline.
    @State private var dropTarget: String?

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitWorkspaceSidebar")
        VStack(alignment: .leading, spacing: 0) {
            destinations
            Divider().overlay(IDEAppearance.ColorToken.border).padding(.vertical, IDEAppearance.Spacing.xs)
            filterField
            refList
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Destinations

    private var destinations: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(visibleDestinations) { destination in
                let selected = destination == controller.destination
                Button { controller.destination = destination } label: {
                    HStack(spacing: IDEAppearance.Spacing.sm) {
                        Image(systemName: destination.symbolName).frame(width: 18)
                        Text(destination.title)
                        Spacer(minLength: 0)
                        if let count = count(for: destination), count > 0 {
                            Text("\(count)")
                                .font(IDEAppearance.Typography.caption)
                                .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: selected))
                        }
                    }
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(selected ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted)
                    .padding(.horizontal, IDEAppearance.Spacing.sm)
                    .frame(height: 26)
                    .background { IDERowFill(isSelected: selected).clipShape(.rect(cornerRadius: IDEAppearance.Radius.control)) }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(IDEAppearance.Spacing.sm)
    }

    /// Submodules are listed only for a repository that has some (or while that destination is showing).
    private var visibleDestinations: [IDEGitWorkspaceDestination] {
        IDEGitWorkspaceDestination.allCases.filter { $0 != .submodules || !gitStatus.submodules.isEmpty || controller.destination == .submodules }
    }

    private func count(for destination: IDEGitWorkspaceDestination) -> Int? {
        switch destination {
        case .history: nil
        case .changes: gitStatus.changes.count
        case .stashes: gitStatus.stashes.count
        case .worktrees: controller.worktrees.count > 1 ? controller.worktrees.count : nil
        case .undoHistory: nil
        case .submodules: gitStatus.submodules.isEmpty ? nil : gitStatus.submodules.count
        }
    }

    // MARK: - Refs

    private var filterField: some View {
        @Bindable var controller = controller
        return HStack(spacing: IDEAppearance.Spacing.xs) {
            Image(systemName: "line.3.horizontal.decrease").foregroundStyle(IDEAppearance.ColorToken.muted)
            TextField("Filter branches and tags", text: $controller.sidebarFilter)
                .textFieldStyle(.plain)
                .font(IDEAppearance.Typography.caption)
                .accessibilityLabel("Filter branches and tags")
            if !controller.sidebarFilter.isEmpty {
                Button { controller.sidebarFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(height: 28)
    }

    private var refList: some View {
        let tree = IDEGitRefTree.build(
            branches: gitStatus.branchInfos, tags: gitStatus.tags, remotes: gitStatus.remoteInfos,
            worktrees: controller.worktreeBranches, stashes: gitStatus.stashes
        )
        let filtering = !controller.sidebarFilter.trimmingCharacters(in: .whitespaces).isEmpty
        let shown = IDEGitRefTree.filter(tree, query: controller.sidebarFilter)
        let rows = IDEGitRefTree.flatten(shown, expanded: controller.expandedRefNodes, forceOpen: filtering)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows, id: \.node.id) { row in
                    refRow(row.node, depth: row.depth, isOpen: filtering || controller.expandedRefNodes.contains(row.node.id))
                }
                if rows.isEmpty {
                    Text(filtering ? "No matching refs." : "No branches yet.")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .padding(IDEAppearance.Spacing.md)
                }
            }
            .padding(.bottom, IDEAppearance.Spacing.sm)
        }
    }

    private func refRow(_ node: IDEGitRefNode, depth: Int, isOpen: Bool) -> some View {
        let expandable = !node.children.isEmpty
        let isSection = node.kind == .section
        return HStack(spacing: IDEAppearance.Spacing.xs) {
            Color.clear.frame(width: CGFloat(depth) * 12)
            if expandable {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(width: 12)
            } else {
                Color.clear.frame(width: 12)
            }
            if !isSection { Image(systemName: symbol(for: node)).foregroundStyle(tint(for: node)).frame(width: 16) }
            Text(isSection ? node.title.uppercased() : node.title)
                .font(isSection ? IDEAppearance.Typography.sidebarHeader : IDEAppearance.Typography.body)
                .fontWeight(node.isCurrent ? .semibold : .regular)
                .foregroundStyle(isSection ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.foreground)
                .lineLimit(1)
                .truncationMode(.middle)
            if isSection || node.kind == .remote || node.kind == .folder {
                Text("\(node.refCount)").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            Spacer(minLength: 0)
            badges(node)
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .frame(height: 24)
        .background(node.isCurrent ? IDEAppearance.ColorToken.selection.opacity(0.5) : .clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { activate(node) }
        .onTapGesture { click(node) }
        .contextMenu { menu(for: node) }
        .modifier(BranchDragSource(operand: operand(of: node), title: node.title))
        .onDrop(of: [.plainText], isTargeted: Binding(
            get: { dropTarget == node.id },
            set: { targeted in
                if targeted { dropTarget = node.id } else if dropTarget == node.id { dropTarget = nil }
            }
        )) { providers in
            guard let target = operand(of: node), case .localBranch = target else { return false }
            return IDEGitDropPerformer.operand(from: providers) { dragged in
                IDEGitDropPerformer.perform(dragged, onto: target, gitStatus: gitStatus)
            }
        }
        .overlay {
            if dropTarget == node.id {
                RoundedRectangle(cornerRadius: IDEAppearance.Radius.selection)
                    .stroke(IDEAppearance.ColorToken.accent, lineWidth: 1.5)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(node))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { click(node) }
        .accessibilityAction(named: "Open") { activate(node) }
    }

    @ViewBuilder
    private func badges(_ node: IDEGitRefNode) -> some View {
        if node.isGone {
            Text("gone").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.error)
        }
        if node.ahead > 0 || node.behind > 0 {
            Text([node.ahead > 0 ? "↑\(node.ahead)" : nil, node.behind > 0 ? "↓\(node.behind)" : nil]
                .compactMap { $0 }.joined(separator: " "))
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        if node.worktreePath != nil {
            Image(systemName: "square.on.square")
                .font(.system(size: 10))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .help("Checked out in another worktree")
        }
    }

    private func symbol(for node: IDEGitRefNode) -> String {
        switch node.kind {
        case .section: ""
        case .remote: "externaldrive.connected.to.line.below"
        case .folder: "folder"
        case .localBranch: node.isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch"
        case .remoteBranch: "arrow.triangle.branch"
        case .tag: "tag"
        case .stash: "archivebox"
        }
    }

    private func tint(for node: IDEGitRefNode) -> Color {
        switch node.kind {
        case .localBranch: node.isCurrent ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.gitAdded
        case .remoteBranch: IDEAppearance.ColorToken.accent
        case .tag: IDEAppearance.ColorToken.warning
        default: IDEAppearance.ColorToken.muted
        }
    }

    private func accessibilityLabel(_ node: IDEGitRefNode) -> String {
        var parts = [node.title]
        switch node.kind {
        case .localBranch: parts.append(node.isCurrent ? "current branch" : "branch")
        case .remoteBranch: parts.append("remote branch")
        case .tag: parts.append("tag")
        case .stash: parts.append("stash")
        default: break
        }
        if node.ahead > 0 { parts.append("\(node.ahead) ahead") }
        if node.behind > 0 { parts.append("\(node.behind) behind") }
        return parts.joined(separator: ", ")
    }

    /// What dragging this row carries: a local or remote branch. Sections, folders and tags drag nothing useful.
    private func operand(of node: IDEGitRefNode) -> IDEGitOperand? {
        guard let name = node.refName else { return nil }
        switch node.kind {
        case .localBranch: return .localBranch(name)
        case .remoteBranch: return .remoteBranch(name)
        default: return nil
        }
    }

    // MARK: - Actions

    /// Sections, remotes and folders open and close; a ref shows its commit in the graph.
    private func click(_ node: IDEGitRefNode) {
        if !node.children.isEmpty || node.kind == .section || node.kind == .remote || node.kind == .folder {
            toggle(node.id)
        } else if node.kind == .stash, let hash = node.tip {
            controller.destination = .stashes
            gitStatus.selectStash(hash)
        } else if let tip = node.tip {
            controller.destination = .history
            controller.reveal(tip)
        }
    }

    /// A double-click checks the ref out (a tag detaches HEAD).
    private func activate(_ node: IDEGitRefNode) {
        guard let name = node.refName else { return }
        switch node.kind {
        case .localBranch, .remoteBranch:
            if let branch = gitStatus.branchInfos.first(where: { $0.name == name }), !branch.isCurrent { gitStatus.checkout(branch) }
        case .tag:
            gitStatus.checkoutRevision(name)
        case .stash:
            if let stash = stash(of: node) { gitStatus.applyStash(stash) }
        default:
            break
        }
    }

    private func toggle(_ id: String) {
        if controller.expandedRefNodes.contains(id) { controller.expandedRefNodes.remove(id) } else { controller.expandedRefNodes.insert(id) }
    }

    private func stash(of node: IDEGitRefNode) -> GitStash? {
        gitStatus.stashes.first { $0.hash == node.tip }
    }

    @ViewBuilder
    private func menu(for node: IDEGitRefNode) -> some View {
        if node.kind == .stash, let stash = stash(of: node) {
            Button("Apply") { gitStatus.applyStash(stash) }
            Button("Apply and Restore Staged Changes") { gitStatus.applyStash(stash, reinstateIndex: true) }
            Button("Pop (Apply and Drop)") { gitStatus.applyStash(stash, drop: true) }
            Divider()
            Button("New Branch from Stash…") { gitStatus.requestBranchFromStash(stash) }
            Button("Copy Revision") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(stash.hash, forType: .string)
            }
            Divider()
            Button("Drop…", role: .destructive) { gitStatus.requestDropStash(stash) }
        } else if let name = node.refName {
            switch node.kind {
            case .localBranch, .remoteBranch:
                if let branch = gitStatus.branchInfos.first(where: { $0.name == name }) {
                    if node.tip != nil { Button("Show in Graph") { if let tip = node.tip { controller.destination = .history; controller.reveal(tip) } } }
                    IDEGitBranchMenu(branch: branch, offersCompare: false)
                }
            case .tag:
                Button("Show in Graph") { if let tip = node.tip { controller.destination = .history; controller.reveal(tip) } }
                Button("Checkout") { gitStatus.checkoutRevision(name) }
                Button("New Branch from \(name)…") { gitStatus.requestNewBranchPrompt(from: name) }
                Button("Push Tag") { gitStatus.pushTag(name) }
            default:
                EmptyView()
            }
            Divider()
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(name, forType: .string)
            }
        }
    }
}

/// Makes a branch row draggable (a section, folder or tag row is not).
private struct BranchDragSource: ViewModifier {
    let operand: IDEGitOperand?
    let title: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if let operand {
            content.onDrag { IDEGitDropPerformer.provider(for: operand) } preview: {
                Text(title).padding(4)
            }
        } else {
            content
        }
    }
}
