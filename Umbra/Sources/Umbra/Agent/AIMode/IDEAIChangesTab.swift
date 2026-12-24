import AgentKit
import func EditorIntelligence.runDetached
import SwiftUI
// swiftlint:disable file_length

/// The diffs the Changes tab shows, computed off the main actor and kept per path. One per window.
@MainActor @Observable
final class IDEAIChangesModel {
    /// What a row can show: the diff against the file as it is now, or why there is none.
    struct Result: Equatable, Sendable {
        var diff: IDEAIUnifiedDiff?
        var note: String?
    }

    /// Files beyond this many (newest first) are listed without a diff.
    static let maximumFiles = 200
    /// A file larger than this is not diffed inline.
    static let maximumBytes = 1_000_000

    private(set) var results: [String: Result] = [:]
    private var scope: IDEAIChangesRefreshKey?

    func reset() { results = [:] }

    var totals: (added: Int, removed: Int) {
        results.values.reduce((0, 0)) { ($0.0 + ($1.diff?.added ?? 0), $0.1 + ($1.diff?.removed ?? 0)) }
    }

    /// Works out each file's diff, "before this chat" against the file now: an open unsaved buffer first,
    /// else the disk. Replaces `results` unless the caller's task was cancelled meanwhile.
    func update(files: [IDEAIChangedFile], root: URL?, unsaved: [String: String], scope: IDEAIChangesRefreshKey? = nil) async {
        if self.scope?.conversationID != scope?.conversationID || self.scope?.root != scope?.root || self.scope?.repositories != scope?.repositories { results = [:] }
        self.scope = scope
        guard let root else {
            results = [:]
            return
        }
        let jobs = files.filter { !$0.isReverted }.prefix(Self.maximumFiles).map { (path: $0.path, original: $0.original) }
        let maximumBytes = Self.maximumBytes
        let routes = scope.flatMap { $0.repositories.isEmpty ? nil : IDEAgentRepositoryScope($0.repositories) }
        let computed = await runDetached(priority: .userInitiated) {
            var out: [String: Result] = [:]
            for job in jobs {
                if Task.isCancelled {
                    return out
                }
                let file: (root: URL, path: String)
                if let routes {
                    guard let target = try? routes.file(job.path, primary: root) else {
                        out[job.path] = Result(diff: nil, note: "Folder unavailable or access removed.")
                        continue
                    }
                    file = target
                } else {
                    file = (root, job.path)
                }
                out[job.path] = Self.result(for: file.path, original: job.original, root: file.root, unsaved: unsaved, maximumBytes: maximumBytes)
            }
            return out
        }
        guard !Task.isCancelled, self.scope == scope else {
            return
        }
        results = computed
    }

    nonisolated private static func result(
        for path: String, original: String?, root: URL, unsaved: [String: String], maximumBytes: Int
    ) -> Result {
        guard let url = try? PathJail(root: root).resolve(path) else {
            return Result(diff: nil, note: "File is outside this chat’s workspace.")
        }
        var current: String?
        if let buffer = unsaved[url.path] {
            current = buffer
        } else if FileManager.default.fileExists(atPath: url.path) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= maximumBytes else {
                return Result(diff: nil, note: "Too large to show here.")
            }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                return Result(diff: nil, note: "Not a text file.")
            }
            current = text
        }
        // `current == nil`: the file is gone now.
        let diff = IDEAIUnifiedDiff.make(original: original, current: current)
        return Result(diff: diff, note: diff.isEmpty ? (current == nil ? "Deleted." : "Same as before this chat.") : nil)
    }
}

/// What the Changes tab's diffs are computed from; a change restarts the work.
struct IDEAIChangesRefreshKey: Hashable {
    var files: [String]
    var isRunning: Bool
    var repositories: [IDEAgentRepository] = []
    var root: URL?
    var conversationID: UUID?
    var modelID: ObjectIdentifier?

    var observedHashes: [UInt64?]

    init(files: [IDEAIChangedFile], isRunning: Bool, root: URL?, conversationID: UUID? = nil, live: [IDEAgentFileChange] = []) {
        self.files = files.map { "\($0.path)|\($0.entryIDs.count)|\($0.isReverted)" }
        self.isRunning = isRunning
        self.root = root
        self.conversationID = conversationID
        observedHashes = live.map(\.observedHash)
    }
}

extension View {
    /// Keeps the window's `aiChanges` diffs current for these files: worked out again off the main actor
    /// whenever the list, the run state or the project changes.
    func ideAIChangesRefresh(files: [IDEAIChangedFile], conversation: IDEAgentConversation, workspace: IDEWorkspace,
                             model: IDEAIChangesModel? = nil) -> some View {
        let changes = model ?? workspace.aiMode.changes
        var key = IDEAIChangesRefreshKey(files: files, isRunning: conversation.isRunning, root: conversation.effectiveRoot,
                                         conversationID: conversation.conversationID, live: conversation.liveChanges)
        key.repositories = conversation.repositoryScope?.repositories ?? []
        key.modelID = ObjectIdentifier(changes)
        let scope = key
        return task(id: scope) {
            await changes.update(
                files: files, root: scope.root, unsaved: scope.repositories.isEmpty ? workspace.unsavedBuffers() : IDEAgentRepositoryWorkspace.buffers(), scope: scope)
        }
    }
}

/// Every file the selected chat's runs changed, with its diff against the file before the chat: expand a
/// row to read it, open it in the diff viewer, or revert all the runs.
struct IDEAIChangesTab: View {
// swiftlint:disable:previous type_body_length
    /// Set when the list is shown in a popover (the docked panel's Changes pill): Escape and opening a
    /// diff or file close it.
    var onDismiss: (() -> Void)?
    @Environment(IDEWorkspace.self) private var workspace
    @State private var expanded: Set<String> = []
    @State private var selectedPath: String?
    @State private var typeahead = IDETypeaheadBuffer()
    @State private var thisTurn = false
    @State private var turnChanges = IDEAIChangesModel()
    @FocusState private var isListFocused: Bool

    @Environment(\.pinnedConversation) private var pinned

    private var conversation: IDEAgentConversation { workspace.agent.shown(pinned) }
    private var changesModel: IDEAIChangesModel { thisTurn ? turnChanges : workspace.aiMode.changes }

    var body: some View {
        // A view builder needs the `let`.
        // swiftlint:disable:next redundant_discardable_let
        let _ = IDEBodyDiagnostics.note("IDEAIChangesTab")
        // Not `entries`: this tab stays open beside a chat whose answer is streaming.
        let changes = conversation.transcriptChanges
        let cards = thisTurn ? Array(changes.cards.suffix(changes.turnCardCount)) : changes.cards
        let files = IDEAIChangedFiles.summarize(cards, live: conversation.liveChanges)
        let listed = Set(files.map(\.path))
        let pending = conversation.isRunning ? changes.turnEditedPaths.filter { !listed.contains($0) } : []
        VStack(spacing: 0) {
            IDEAgentWorkerReviewButton(agent: workspace.agent, chat: conversation)
            Picker("Show changes from", selection: $thisTurn) {
                Text("This chat").tag(false)
                Text("This turn").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(IDEAppearance.Spacing.sm)
            if conversation.changeScanLimited || changes.cards.last?.changeScanLimited == true {
                Text("File scan has limited coverage. Large, binary, and unreadable files may be missing.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, IDEAppearance.Spacing.sm)
            }
            if files.isEmpty && pending.isEmpty {
                IDEAIInspectorEmptyState(
                    symbol: "plusminus.circle", title: "No changes yet",
                    message: "Files the agent edits appear here, with what changed.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    header(files: files)
                    Divider().overlay(IDEAppearance.ColorToken.border)
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                if !pending.isEmpty { pendingSection(pending) }
                                ForEach(files) { file in
                                    row(for: file)
                                        .id(file.path)
                                    Divider().overlay(IDEAppearance.ColorToken.border.opacity(0.5))
                                }
                            }
                        }
                        .focusable()
                        .focused($isListFocused)
                        .focusEffectDisabled()
                        .onKeyPress(phases: [.down, .repeat]) { press in
                            handleKey(press, files: files)
                        }
                        .onChange(of: selectedPath) { _, path in
                            if let path { proxy.scrollTo(path) }
                        }
                    }
                }
            }
        }
        .ideAIChangesRefresh(files: files, conversation: conversation, workspace: workspace, model: changesModel)
    }

    // MARK: - Header

    private func header(files: [IDEAIChangedFile]) -> some View {
        let live = files.filter { !$0.isReverted }
        let totals = changesModel.totals
        return HStack(spacing: IDEAppearance.Spacing.xs) {
            Text("\(live.count) \(live.count == 1 ? "file" : "files") changed")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
            if totals.added + totals.removed > 0 {
                Text("+\(totals.added)")
                    .foregroundStyle(IDEAppearance.ColorToken.gitAdded)
                Text("−\(totals.removed)")
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
            Spacer(minLength: 0)
            Button(thisTurn ? "Revert Turn" : "Revert All") {
                conversation.revertRuns(entryIDs: Array(Set(live.flatMap(\.entryIDs))))
            }
            .controlSize(.small)
            .disabled(conversation.isRunning || !live.contains { !$0.entryIDs.isEmpty })
            .help(conversation.isRunning
                ? "Wait for the run to finish"
                : "Restore the listed runs’ edits and keep any later changes you made")
        }
        .font(IDEAppearance.Typography.monoSmall)
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs + 2)
    }

    private func pendingSection(_ paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Editing now")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            ForEach(paths, id: \.self) { path in
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    ProgressView().controlSize(.mini)
                    Text(path)
                        .font(IDEAppearance.Typography.monoSmall)
                        .foregroundStyle(IDEAppearance.ColorToken.foreground)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Rows

    private func row(for file: IDEAIChangedFile) -> some View {
        let isExpanded = expanded.contains(file.path)
        let result = changesModel.results[file.path]
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                isListFocused = true
                selectedPath = file.path
                if isExpanded { expanded.remove(file.path) } else { expanded.insert(file.path) }
            } label: {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    IDEDisclosureChevron(
                        isExpanded: isExpanded,
                        size: IDEAppearance.IconSize.breadcrumbChevron
                    )
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    Image(systemName: file.isDeletion ? "minus.circle" : file.isCreation ? "plus.circle" : "doc.text")
                        .foregroundStyle(file.isDeletion ? IDEAppearance.ColorToken.error
                            : file.isCreation ? IDEAppearance.ColorToken.gitAdded : IDEAppearance.ColorToken.gitModified)
                    Text(file.name)
                        .font(IDEAppearance.Typography.body)
                        .foregroundStyle(IDEAppearance.ColorToken.foreground)
                        .lineLimit(1)
                    if !file.folder.isEmpty {
                        Text(file.folder)
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    Spacer(minLength: 0)
                    if file.isReverted {
                        Text("Reverted").foregroundStyle(IDEAppearance.ColorToken.muted)
                    } else if file.hasConflict {
                        Text("changed since").foregroundStyle(IDEAppearance.ColorToken.error)
                    } else {
                        if file.inferredFromDisk { Text("Observed").foregroundStyle(IDEAppearance.ColorToken.muted) }
                        if let diff = result?.diff, !diff.isEmpty {
                            Text("+\(diff.added)").foregroundStyle(IDEAppearance.ColorToken.gitAdded)
                            Text("−\(diff.removed)").foregroundStyle(IDEAppearance.ColorToken.error)
                        }
                    }
                }
                .font(IDEAppearance.Typography.monoSmall)
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, IDEAppearance.Spacing.xs + 2)
                .background(IDERowFill(isSelected: selectedPath == file.path))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(file.isReverted ? 0.55 : 1)
            .contextMenu {
                Button("Open Diff in Editor") { openDiff(file) }
                Button("Open File") {
                    onDismiss?()
                    Task { await openFile(file) }
                }
                Divider()
                Button("Copy Path") { IDEAgentPathCopy.copy(file.path) }
            }
            .help(file.path)
            .accessibilityLabel(
                "\(file.path), \(file.isDeletion ? "deleted" : file.isCreation ? "created" : "modified")"
                    + (file.isReverted ? ", reverted" : ""))
            .accessibilityHint(isExpanded ? "Hide the changes" : "Show the changes")

            if isExpanded { expandedBody(file, result: result) }
        }
    }

    @ViewBuilder
    private func expandedBody(_ file: IDEAIChangedFile, result: IDEAIChangesModel.Result?) -> some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            if let source = file.renamedFrom ?? file.possibleRenameFrom {
                Text(file.renamedFrom == nil ? "Possible rename from \(source)" : "Renamed from \(source)")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if file.inferredFromDisk && !file.isReverted {
                Text("Observed on disk during the run. The writer could not be confirmed.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if file.isReverted {
                Text("Every run that changed this file was reverted.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } else if let diff = result?.diff, !diff.isEmpty {
                IDEAgentDiffView(diff: diff.text, maxHeight: 360, hasFileHeader: false)
            } else if let note = result?.note {
                Text(note)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } else {
                ProgressView().controlSize(.small)
            }
            Button("Open in Diff Viewer") { openDiff(file) }
                .controlSize(.small)
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.bottom, IDEAppearance.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func handleKey(_ press: KeyPress, files: [IDEAIChangedFile]) -> KeyPress.Result {
        let paths = files.map(\.path)
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            if let next = IDEListNeighbor.move(selectedPath, in: paths, by: press.key == .downArrow ? 1 : -1) {
                selectedPath = next
                isListFocused = true
            }
            return .handled
        case .rightArrow:
            typeahead.reset()
            if let selectedPath { expanded.insert(selectedPath) }
            return .handled
        case .leftArrow:
            typeahead.reset()
            if let selectedPath { expanded.remove(selectedPath) }
            return .handled
        case .return:
            typeahead.reset()
            if let selectedPath, let file = files.first(where: { $0.path == selectedPath }) {
                openDiff(file)
            }
            return .handled
        case .escape:
            typeahead.reset()
            if let onDismiss { onDismiss() } else { workspace.focusActiveEditor() }
            return .handled
        default:
            guard let character = IDEListTypeahead.character(from: press) else {
                return .ignored
            }
            if let path = IDEListTypeahead.match(
                query: typeahead.typed(character),
                in: paths,
                selected: selectedPath,
                title: { path in files.first { $0.path == path }?.name ?? "" }
            ) {
                selectedPath = path
                isListFocused = true
            }
            return .handled
        }
    }

    private func openDiff(_ file: IDEAIChangedFile) {
        if workspace.presentsBackgroundAgent {
            workspace.agent.showToast(.init(title: "Open the project window to compare files in the editor."))
            return
        }
        onDismiss?()
        conversation.showDiff(for: IDEAgentFileChange(path: file.path, original: file.original))
    }

    private func openFile(_ file: IDEAIChangedFile) async {
        if workspace.presentsBackgroundAgent {
            workspace.agent.showToast(.init(title: "Open the project window to view this file.", detail: file.path))
            return
        }
        guard let target = conversation.fileLocation(for: file.path), let url = try? PathJail(root: target.root).resolve(target.path) else {
            return
        }
        workspace.mode.showEditorBesideChat()
        await workspace.openDocument(from: url)
    }
}

/// An icon, a line and a hint, for a tab with nothing to show yet.
struct IDEAIInspectorEmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: symbol)
                .font(.system(size: 22))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(title)
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
            Text(message)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
