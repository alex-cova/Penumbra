import GitIntelligence
import SwiftUI

/// The workspace's right card: the selected commit (message, author, parents, branches, files with their
/// line counts and the diff of the picked file), two selected commits compared, or the uncommitted changes.
struct IDEGitCommitInspector: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var controller: IDEGitWorkspaceController { workspace.gitWorkspace }
    private var model: IDEGitInspectorModel { controller.inspector }
    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    /// What the selection asks for, so one `task(id:)` reloads when it changes and not otherwise.
    private var request: Request {
        let ids = controller.selectedCommitHashes
        if ids.isEmpty { return .none }
        if ids == [GitGraphLayout.workingTreeHash] { return .workingTree }
        let real = ids.subtracting([GitGraphLayout.workingTreeHash])
        if real.count == 1, let id = real.first { return .commit(id) }
        if real.count == 2 {
            // The older commit (further down the list) is the left side.
            let ordered = real.sorted { (controller.history.index(of: $0) ?? 0) > (controller.history.index(of: $1) ?? 0) }
            return .compare(older: ordered[0], newer: ordered[1])
        }
        return .many(real.count)
    }

    enum Request: Equatable {
        case none, workingTree, commit(String), compare(older: String, newer: String), many(Int)
    }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitCommitInspector")
        let request = request
        VStack(spacing: 0) {
            content(request)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: request) { load(request) }
        .onChange(of: gitStatus.refsGeneration) { _, _ in
            model.invalidate()
            load(request)
        }
    }

    private func load(_ request: Request) {
        switch request {
        case .commit(let hash): model.showCommit(hash)
        case .compare(let older, let newer): model.showComparison(older: older, newer: newer)
        default: model.showNothing()
        }
    }

    @ViewBuilder
    private func content(_ request: Request) -> some View {
        switch request {
        case .none:
            note("Select a commit to see its message, files and changes.", symbol: "circle.hexagongrid")
        case .many(let count):
            note("\(count) commits selected. Select one to inspect it, or two to compare them.", symbol: "square.stack.3d.up")
        case .workingTree:
            workingTree
        case .commit, .compare:
            switch model.content {
            case .empty, .loading:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                note(message, symbol: "exclamationmark.triangle")
            case .commit(let details):
                commitView(details)
            case .comparison(let comparison):
                comparisonView(comparison)
            }
        }
    }

    private func note(_ text: String, symbol: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 24)).foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(text)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .multilineTextAlignment(.center)
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var workingTree: some View {
        let count = gitStatus.changes.count
        return VStack(spacing: 10) {
            Image(systemName: "pencil.and.list.clipboard").font(.system(size: 24)).foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(count == 1 ? "1 uncommitted change" : "\(count) uncommitted changes")
                .font(IDEAppearance.Typography.body)
            Button("Show in Changes") { controller.destination = .changes }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - One commit

    private func commitView(_ details: IDEGitInspectorModel.CommitDetails) -> some View {
        GeometryReader { proxy in
            let showsDiff = diffRequest(for: details) != nil
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
                        header(details)
                        fileSection(files: details.files.map { ($0.file, $0.additions, $0.deletions) }, hash: details.commit.hash)
                    }
                    .padding(IDEAppearance.Spacing.md)
                }
                .frame(height: showsDiff ? proxy.size.height * 0.42 : proxy.size.height)
                if let diff = diffRequest(for: details) {
                    Divider().overlay(IDEAppearance.ColorToken.border)
                    diffPane(diff)
                }
            }
        }
    }

    private func header(_ details: IDEGitInspectorModel.CommitDetails) -> some View {
        let commit = details.commit
        return VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text(commit.subject)
                .font(IDEAppearance.Typography.sectionHeader)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !details.body.isEmpty {
                Text(details.body)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Text(commit.author).font(IDEAppearance.Typography.body)
                Text(commit.email).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            .textSelection(.enabled)
            Text(commit.date.formatted(date: .abbreviated, time: .shortened) + " · " + commit.date.formatted(.relative(presentation: .named)))
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Text(commit.hash)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button { copy(commit.hash) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.plain)
                    .help("Copy the full SHA")
                    .accessibilityLabel("Copy SHA")
                Button { controller.openCommitOnWeb(commit.hash, copy: false) } label: { Image(systemName: "arrow.up.right.square") }
                    .buttonStyle(.plain)
                    .help("Open on the hosting site")
                    .accessibilityLabel("Open on web")
            }
            if !commit.parents.isEmpty {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Text(commit.parents.count == 1 ? "Parent" : "Parents")
                        .font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                    ForEach(commit.parents, id: \.self) { parent in
                        Button(String(parent.prefix(7))) { controller.reveal(parent) }
                            .buttonStyle(.link)
                            .font(IDEAppearance.Typography.monoSmall)
                    }
                }
            }
            if !details.branches.isEmpty {
                Text("In " + details.branches.prefix(6).joined(separator: ", ") + (details.branches.count > 6 ? " and \(details.branches.count - 6) more" : ""))
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Two commits

    private func comparisonView(_ comparison: IDEGitInspectorModel.Comparison) -> some View {
        GeometryReader { proxy in
            let showsDiff = comparisonDiff(comparison) != nil
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
                        Text("Comparing two commits").font(IDEAppearance.Typography.sectionHeader)
                        compareEnd("From", comparison.older)
                        compareEnd("To", comparison.newer)
                        if comparison.commitsOnlyInNewer > 0 {
                            Text("\(comparison.commitsOnlyInNewer) commits are only in the newer side.")
                                .font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                        }
                        fileSection(files: comparison.files.map { ($0, nil, nil) }, hash: nil)
                    }
                    .padding(IDEAppearance.Spacing.md)
                }
                .frame(height: showsDiff ? proxy.size.height * 0.42 : proxy.size.height)
                if let diff = comparisonDiff(comparison) {
                    Divider().overlay(IDEAppearance.ColorToken.border)
                    diffPane(diff)
                }
            }
        }
    }

    private func compareEnd(_ label: String, _ commit: GitCommit?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: IDEAppearance.Spacing.sm) {
            Text(label).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted).frame(width: 36, alignment: .leading)
            if let commit {
                Text(commit.shortHash).font(IDEAppearance.Typography.monoSmall).foregroundStyle(IDEAppearance.ColorToken.muted)
                Text(commit.subject).font(IDEAppearance.Typography.body).lineLimit(2)
            }
        }
    }

    // MARK: - Files and diff

    private func fileSection(files: [(file: GitChangedFile, additions: Int?, deletions: Int?)], hash: String?) -> some View {
        let added = files.reduce(0) { $0 + ($1.additions ?? 0) }
        let removed = files.reduce(0) { $0 + ($1.deletions ?? 0) }
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(files.count == 1 ? "1 file changed" : "\(files.count) files changed")
                    .font(IDEAppearance.Typography.sidebarHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer()
                if hash != nil {
                    Text("+\(added)").foregroundStyle(Color(red: 0.25, green: 0.72, blue: 0.4))
                    Text("−\(removed)").foregroundStyle(Color(red: 0.9, green: 0.35, blue: 0.35))
                }
            }
            .font(IDEAppearance.Typography.caption)
            ForEach(files, id: \.file.path) { entry in
                fileRow(entry.file, additions: entry.additions, deletions: entry.deletions, hash: hash)
            }
        }
    }

    private func fileRow(_ file: GitChangedFile, additions: Int?, deletions: Int?, hash: String?) -> some View {
        let selected = model.selectedFile == file.path
        let name = (file.path as NSString).lastPathComponent
        let directory = (file.path as NSString).deletingLastPathComponent
        return HStack(spacing: IDEAppearance.Spacing.sm) {
            Text(String(file.status))
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(statusColor(file.status))
                .frame(width: 14)
            Text(name).font(IDEAppearance.Typography.body).lineLimit(1)
            if !directory.isEmpty {
                Text(directory).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 0)
            if let additions { Text("+\(additions)").foregroundStyle(Color(red: 0.25, green: 0.72, blue: 0.4)) }
            if let deletions { Text("−\(deletions)").foregroundStyle(Color(red: 0.9, green: 0.35, blue: 0.35)) }
            if hash != nil, additions == nil, deletions == nil { Text("binary").foregroundStyle(IDEAppearance.ColorToken.muted) }
        }
        .font(IDEAppearance.Typography.caption)
        .padding(.horizontal, IDEAppearance.Spacing.xs)
        .frame(height: 24)
        .background(selected ? IDEAppearance.ColorToken.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { openInTab(file) }
        .onTapGesture { model.selectedFile = selected ? nil : file.path }
        .contextMenu {
            Button("Open Diff in a Tab") { openInTab(file) }
            Button("Copy Path") { copy(file.path) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(IDEGitChangePresentation.spoken(file.status, path: file.path))
        .accessibilityValue([additions.map { "\($0) added" }, deletions.map { "\($0) removed" }].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .ideRowActions(openName: "Open Diff in a Tab", select: { model.selectedFile = selected ? nil : file.path }, open: { openInTab(file) })
    }

    private func statusColor(_ status: Character) -> Color {
        switch status {
        case "A": Color(red: 0.25, green: 0.72, blue: 0.4)
        case "D": Color(red: 0.9, green: 0.35, blue: 0.35)
        case "R", "C": Color(red: 0.4, green: 0.6, blue: 0.95)
        default: Color(red: 0.85, green: 0.65, blue: 0.2)
        }
    }

    private struct DiffSelection {
        var request: IDEDiffRequest
        var siblings: [IDEDiffRequest]
        var paths: [String]
    }

    private func diffRequest(for details: IDEGitInspectorModel.CommitDetails) -> DiffSelection? {
        guard let path = model.selectedFile else { return nil }
        let files = details.files.map(\.file)
        guard let index = files.firstIndex(where: { $0.path == path }) else { return nil }
        let requests = workspace.diffs.commitDiffRequests(hash: details.commit.hash, shortHash: details.commit.shortHash, files: files)
        guard requests.indices.contains(index) else { return nil }
        return DiffSelection(request: requests[index], siblings: requests, paths: files.map(\.path))
    }

    private func comparisonDiff(_ comparison: IDEGitInspectorModel.Comparison) -> DiffSelection? {
        guard let path = model.selectedFile, let older = comparison.older, let newer = comparison.newer,
              let root = gitStatus.repositoryRootPath,
              let index = comparison.files.firstIndex(where: { $0.path == path }) else { return nil }
        let requests = comparison.files.map {
            IDEDiffRequest.revisions(left: older.hash, right: newer.hash, path: $0.path, oldPath: $0.oldPath, repositoryRoot: root)
        }
        return DiffSelection(request: requests[index], siblings: requests, paths: comparison.files.map(\.path))
    }

    private func diffPane(_ selection: DiffSelection) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(((selection.request.filePath ?? "") as NSString).lastPathComponent)
                    .font(IDEAppearance.Typography.caption)
                    .lineLimit(1)
                Spacer()
                Button { model.selectedFile = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .help("Close the diff")
                    .accessibilityLabel("Close diff")
            }
            .padding(.horizontal, IDEAppearance.Spacing.md)
            .frame(height: 24)
            IDEEmbeddedDiffView(
                workspace: workspace,
                request: selection.request,
                siblings: selection.siblings,
                onRequestChanged: { request in
                    if let index = selection.siblings.firstIndex(where: { $0.id == request.id }), selection.paths.indices.contains(index) {
                        model.selectedFile = selection.paths[index]
                    }
                }
            )
            .id(selection.request.id)
        }
    }

    private func openInTab(_ file: GitChangedFile) {
        switch model.content {
        case .commit(let details):
            workspace.diffs.openCommitDiff(
                hash: details.commit.hash, shortHash: details.commit.shortHash, file: file, files: details.files.map(\.file)
            )
        case .comparison(let comparison):
            guard let older = comparison.older, let newer = comparison.newer, let root = gitStatus.repositoryRootPath else { return }
            let requests = comparison.files.map {
                IDEDiffRequest.revisions(left: older.hash, right: newer.hash, path: $0.path, oldPath: $0.oldPath, repositoryRoot: root)
            }
            if let index = comparison.files.firstIndex(where: { $0.path == file.path }) {
                workspace.diffs.openDiff(requests[index], siblings: requests)
            }
        default:
            break
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
