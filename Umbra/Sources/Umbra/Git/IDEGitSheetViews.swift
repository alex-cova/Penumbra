import GitIntelligence
import SwiftUI

// swiftlint:disable file_length

/// Renders the git sheet that is current in the window's `IDEGitSheetQueue`.
struct IDEGitSheetHost: View {
    @Environment(IDEWorkspace.self) private var workspace
    let sheet: IDEGitSheet

    var body: some View {
        Group {
            switch sheet {
            case .credential(let request):
                IDEGitCredentialSheet(request: request, sheetID: sheet.id)
            case .smartCheckout(let request):
                IDEGitSmartCheckoutSheet(request: request, sheetID: sheet.id)
            case .update(let request):
                IDEGitUpdateSheet(request: request, sheetID: sheet.id)
            case .push(let request):
                IDEGitPushSheet(request: request, sheetID: sheet.id)
            case .textPrompt(let prompt):
                IDEGitTextPromptSheet(prompt: prompt, sheetID: sheet.id)
            case .confirm(let confirmation):
                IDEGitConfirmationSheet(confirmation: confirmation, sheetID: sheet.id)
            case .deleteMerged(let request):
                IDEGitDeleteMergedSheet(request: request, sheetID: sheet.id)
            case .stash(let request):
                IDEGitStashSheet(request: request, sheetID: sheet.id)
            case .reset(let request):
                IDEGitResetSheet(request: request, sheetID: sheet.id)
            case .rebase(let request):
                IDEGitRebaseSheet(request: request, sheetID: sheet.id)
            case .operation(let request):
                IDEGitOperationSheet(request: request, sheetID: sheet.id)
            case .undo(let request):
                IDEGitUndoSheet(request: request, sheetID: sheet.id)
            case .newWorktree(let request):
                IDEGitNewWorktreeSheet(request: request, sheetID: sheet.id)
            case .commitChecks(let request):
                IDEGitCommitChecksSheet(request: request, sheetID: sheet.id)
            case .clone(let request):
                IDEGitCloneSheet(model: request.model, sheetID: sheet.id)
            case .githubBrowse(let request):
                IDEGitHubBrowseSheet(model: request.model, sheetID: sheet.id)
            case .githubPublish(let request):
                IDEGitHubPublishSheet(model: request.model, sheetID: sheet.id)
            }
        }
        .padding(IDEAppearance.Spacing.lg)
        .environment(workspace)
        .preferredColorScheme(IDEAppearance.preferredColorScheme)
    }
}

/// Title, body and a trailing button row, so every git sheet looks alike.
private struct IDEGitSheetLayout<Content: View, Buttons: View>: View {
    let title: String
    var subtitle: String?
    var width: CGFloat = 460
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(IDEAppearance.Typography.sectionHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                if let subtitle {
                    Text(subtitle)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            }
            content
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Spacer(minLength: 0)
                buttons
            }
        }
        .frame(width: width)
    }
}

// MARK: - Credentials

struct IDEGitCredentialSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitCredentialRequest
    let sheetID: String
    @State private var text = ""
    @FocusState private var focused: Bool

    private var title: String {
        switch request.kind {
        case .username:
            "Git Needs a User Name"
        case .secret:
            "Git Needs a Password"
        case .confirmation:
            "Confirm Connection"
        case .text:
            "Git Needs an Answer"
        }
    }

    var body: some View {
        IDEGitSheetLayout(title: title) {
            Text(request.prompt.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            switch request.kind {
            case .confirmation:
                EmptyView()
            case .secret:
                IDETextField(text: $text, placeholder: "", isSecure: true, focused: $focused, onSubmit: submit)
            case .username, .text:
                IDETextField(text: $text, placeholder: "", focused: $focused, onSubmit: submit)
            }
        } buttons: {
            if request.kind == .confirmation {
                Button("No") { finish { request.answer("no") } }
                Button("Yes") { finish { request.answer("yes") } }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { finish { request.resolve(.cancel) } }
                    .keyboardShortcut(.cancelAction)
                Button("OK", action: submit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { focused = true }
    }

    private func submit() { finish { request.answer(text) } }

    private func finish(_ action: () -> Void) {
        action()
        workspace.gitStatus.sheets.finish(sheetID)
    }
}

// MARK: - Smart checkout

struct IDEGitSmartCheckoutSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitSmartCheckoutRequest
    let sheetID: String

    var body: some View {
        IDEGitSheetLayout(
            title: "Local Changes Would Be Overwritten",
            subtitle: "Checking out \(request.branch) would overwrite these files:"
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(request.files, id: \.self) { file in
                        Text(file)
                            .font(IDEAppearance.Typography.monoSmall)
                            .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            Text("Smart Checkout saves your changes, switches branches, and puts them back on the new branch.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } buttons: {
            Button("Cancel") { finish {} }
                .keyboardShortcut(.cancelAction)
            Button("Force Checkout…", role: .destructive) {
                finish {
                    let branch = request.branch
                    workspace.gitStatus.sheets.present(.confirm(IDEGitConfirmation(
                        title: "Discard Local Changes?",
                        message: "Your changes to \(request.files.count) \(request.files.count == 1 ? "file" : "files") will be lost.",
                        confirmTitle: "Discard and Check Out",
                        isDestructive: true
                    ) { workspace.gitStatus.forceCheckout(branch: request.isRemote ? branch : branch) }))
                }
            }
            .disabled(request.isRemote)
            Button("Smart Checkout") {
                finish { workspace.gitStatus.smartCheckout(request) }
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private func finish(_ action: () -> Void) {
        workspace.gitStatus.sheets.finish(sheetID)
        action()
    }
}

// MARK: - Update project

struct IDEGitUpdateSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitUpdateRequest
    let sheetID: String
    @State private var rebase: Bool
    @State private var autostash = true
    @State private var dontAskAgain = false

    init(request: IDEGitUpdateRequest, sheetID: String) {
        self.request = request
        self.sheetID = sheetID
        _rebase = State(initialValue: request.strategy == .rebase)
    }

    var body: some View {
        IDEGitSheetLayout(
            title: "Update Project",
            subtitle: subtitle
        ) {
            Picker("How to update", selection: $rebase) {
                Text("Merge incoming changes").tag(false)
                Text("Rebase onto incoming changes").tag(true)
            }
            .pickerStyle(.radioGroup)
            Toggle("Save and restore uncommitted changes", isOn: $autostash)
            Toggle("Don't ask again", isOn: $dontAskAgain)
                .font(IDEAppearance.Typography.caption)
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button("Update") {
                let strategy: GitPullStrategy = rebase ? .rebase : .merge
                IDEGitPreferences.updateStrategy = strategy
                if dontAskAgain { IDEGitPreferences.asksBeforeUpdate = false }
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.update(strategy: strategy, autostash: autostash)
                workspace.showSourceControl()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var subtitle: String {
        switch (request.branch, request.upstream) {
        case let (branch?, upstream?):
            "\(branch) ← \(upstream)"
        case (let branch?, nil):
            "\(branch) has no upstream branch yet"
        default:
            "Fetch and integrate the remote changes"
        }
    }
}

// MARK: - Push

struct IDEGitPushSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitPushRequest
    let sheetID: String

    @State private var remote: String
    @State private var target: String
    @State private var setUpstream: Bool
    @State private var force = false
    @State private var tags: GitPushOptions.Tags = .none
    @State private var commits: [GitCommit] = []
    @State private var isLoading = true
    @State private var expanded: String?
    @State private var files: [String: [GitChangedFile]] = [:]
    @State private var selected: IDEGitPushKeyboard.Row?
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isListFocused: Bool

    init(request: IDEGitPushRequest, sheetID: String) {
        self.request = request
        self.sheetID = sheetID
        _remote = State(initialValue: request.remote)
        _target = State(initialValue: request.targetBranch)
        _setUpstream = State(initialValue: request.setsUpstream)
    }

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    private var forceIsRefused: Bool {
        force && IDEGitPreferences.isProtected(target)
    }

    private var canPush: Bool {
        !remote.isEmpty && !target.trimmingCharacters(in: .whitespaces).isEmpty && !forceIsRefused
    }

    var body: some View {
        IDEGitSheetLayout(title: "Push Commits", subtitle: "\(request.branch) → \(remote)/\(target)", width: 560) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Picker("Remote", selection: $remote) {
                    ForEach(request.remotes, id: \.self) { Text($0).tag($0) }
                }
                .fixedSize()
                IDETextField(text: $target, placeholder: "Branch", font: IDEAppearance.Typography.monoSmall)
            }
            commitList
            HStack(spacing: IDEAppearance.Spacing.md) {
                Toggle("Set as upstream", isOn: $setUpstream)
                Toggle("Force (with lease)", isOn: $force)
                Picker("Tags", selection: $tags) {
                    Text("No tags").tag(GitPushOptions.Tags.none)
                    Text("Tags on pushed commits").tag(GitPushOptions.Tags.following)
                    Text("All tags").tag(GitPushOptions.Tags.all)
                }
                .fixedSize()
            }
            .font(IDEAppearance.Typography.caption)
            if forceIsRefused {
                Text("\(target) is a protected branch: force push is not allowed.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
        } buttons: {
            Button("Cancel") { gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button(force ? "Force Push" : "Push") {
                let options = GitPushOptions(
                    remote: remote, source: request.branch, targetBranch: target.trimmingCharacters(in: .whitespaces),
                    setUpstream: setUpstream, forceWithLease: force, tags: tags)
                gitStatus.sheets.finish(sheetID)
                gitStatus.push(options)
                workspace.showSourceControl()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canPush)
        }
        .task(id: "\(remote)/\(target)") {
            isLoading = true
            expanded = nil
            selected = nil
            files = [:]
            commits = await gitStatus.outgoingCommits(source: request.branch, remote: remote, target: target)
            isLoading = false
        }
    }

    private var keyboardRows: [IDEGitPushKeyboard.Row] {
        IDEGitPushKeyboard.flatten(commits: commits, expanded: expanded, files: files)
    }

    private var commitList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if commits.isEmpty {
                        Text(isLoading ? "Loading…" : "Nothing to push: \(remote)/\(target) already has these commits.")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .padding(IDEAppearance.Spacing.sm)
                    }
                    ForEach(commits) { commit in
                        VStack(alignment: .leading, spacing: 0) {
                            Button {
                                isListFocused = true
                                selected = .commit(commit.hash)
                                toggle(commit)
                            } label: {
                                HStack(spacing: IDEAppearance.Spacing.sm) {
                                    IDEDisclosureChevron(isExpanded: expanded == commit.hash)
                                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                                    Text(commit.subject).lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text(commit.shortHash)
                                        .font(IDEAppearance.Typography.monoSmall)
                                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                                }
                                .font(IDEAppearance.Typography.caption)
                                .padding(.vertical, 3)
                                .padding(.horizontal, IDEAppearance.Spacing.sm)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(selected == .commit(commit.hash) ? IDEAppearance.ColorToken.selection : .clear)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(IDEGitPushKeyboard.Row.commit(commit.hash))
                            if expanded == commit.hash {
                                ForEach(files[commit.hash] ?? []) { file in
                                    Button {
                                        isListFocused = true
                                        selected = .file(commit: commit.hash, path: file.path)
                                        open(file, of: commit)
                                    } label: {
                                        Text("\(String(file.status))  \(file.path)")
                                            .font(IDEAppearance.Typography.monoSmall)
                                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                                            .padding(.leading, IDEAppearance.Spacing.xl)
                                            .padding(.vertical, IDEAppearance.Spacing.xxs)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(
                                                selected == .file(commit: commit.hash, path: file.path)
                                                    ? IDEAppearance.ColorToken.selection : .clear
                                            )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .id(IDEGitPushKeyboard.Row.file(commit: commit.hash, path: file.path))
                                }
                            }
                        }
                    }
                }
            }
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleListKey(press)
            }
            .onChange(of: selected) { _, row in
                if let row { proxy.scrollTo(row) }
            }
        }
        .frame(height: 200)
        .background(IDEAppearance.ColorToken.editor)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func handleListKey(_ press: KeyPress) -> KeyPress.Result {
        let rows = keyboardRows
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            if let next = IDEListNeighbor.move(selected, in: rows, by: press.key == .downArrow ? 1 : -1) {
                selected = next
                isListFocused = true
            }
            return .handled
        case .rightArrow:
            typeahead.reset()
            if case .commit(let hash) = selected, let commit = commit(hash) {
                expand(commit)
            }
            return .handled
        case .leftArrow:
            typeahead.reset()
            switch selected {
            case .file(let hash, _):
                selected = .commit(hash)
            case .commit(let hash) where expanded == hash:
                expanded = nil
            default:
                break
            }
            return .handled
        case .return:
            typeahead.reset()
            switch selected {
            case let .file(hash, path):
                open(path, of: hash)
                return .handled
            case .commit(let hash):
                if let commit = commit(hash) { toggle(commit) }
                return .handled
            case nil:
                return .ignored
            }
        case .escape:
            typeahead.reset()
            return .ignored
        default:
            guard let character = IDEListTypeahead.character(from: press) else {
                return .ignored
            }
            if let row = IDEListTypeahead.match(
                query: typeahead.typed(character),
                in: rows,
                selected: selected,
                title: { IDEGitPushKeyboard.title($0, commits: commits) }
            ) {
                selected = row
                isListFocused = true
            }
            return .handled
        }
    }

    private func commit(_ hash: String) -> GitCommit? {
        commits.first { $0.hash == hash }
    }

    private func toggle(_ commit: GitCommit) {
        if expanded == commit.hash {
            expanded = nil
            return
        }
        expand(commit)
    }

    private func expand(_ commit: GitCommit) {
        expanded = commit.hash
        guard files[commit.hash] == nil else {
            return
        }
        Task { files[commit.hash] = await gitStatus.commitFiles(hash: commit.hash) }
    }

    private func open(_ file: GitChangedFile, of commit: GitCommit) {
        workspace.diffs.openCommitDiff(
            hash: commit.hash, shortHash: commit.shortHash, file: file,
            files: files[commit.hash] ?? [])
    }

    private func open(_ path: String, of hash: String) {
        guard let commit = commit(hash),
              let file = files[hash]?.first(where: { $0.path == path }) else { return }
        open(file, of: commit)
    }
}

/// Painted Push-sheet order: outgoing commits, then that commit's files while it is open.
enum IDEGitPushKeyboard {
    enum Row: Hashable {
        case commit(String)
        case file(commit: String, path: String)
    }

    static func flatten(
        commits: [GitCommit], expanded: String?, files: [String: [GitChangedFile]]
    ) -> [Row] {
        var rows: [Row] = []
        for commit in commits {
            rows.append(.commit(commit.hash))
            if expanded == commit.hash {
                for file in files[commit.hash] ?? [] {
                    rows.append(.file(commit: commit.hash, path: file.path))
                }
            }
        }
        return rows
    }

    static func title(_ row: Row, commits: [GitCommit]) -> String {
        switch row {
        case .commit(let hash):
            commits.first { $0.hash == hash }?.subject ?? hash
        case .file(_, let path):
            path
        }
    }
}

// MARK: - Text prompt, confirmation

struct IDEGitTextPromptSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let prompt: IDEGitTextPrompt
    let sheetID: String
    @State private var text: String
    @FocusState private var focused: Bool

    init(prompt: IDEGitTextPrompt, sheetID: String) {
        self.prompt = prompt
        self.sheetID = sheetID
        _text = State(initialValue: prompt.initial)
    }

    private var problem: String? { prompt.validate(text) }

    var body: some View {
        IDEGitSheetLayout(title: prompt.title, subtitle: prompt.message.isEmpty ? nil : prompt.message, width: 380) {
            IDETextField(text: $text, placeholder: prompt.placeholder, focused: $focused, onSubmit: confirm)
            if let problem, !text.isEmpty {
                Text(problem)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button(prompt.confirmTitle, action: confirm)
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
        }
        .onAppear { focused = true }
    }

    private func confirm() {
        guard problem == nil else {
            return
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        workspace.gitStatus.sheets.finish(sheetID)
        prompt.action(value)
    }
}

struct IDEGitConfirmationSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let confirmation: IDEGitConfirmation
    let sheetID: String

    var body: some View {
        IDEGitSheetLayout(title: confirmation.title, subtitle: confirmation.message, width: 380) {
            EmptyView()
        } buttons: {
            Button("Cancel") {
                workspace.gitStatus.sheets.finish(sheetID)
                confirmation.onCancel?()
            }
            .keyboardShortcut(.cancelAction)
            Button(confirmation.confirmTitle, role: confirmation.isDestructive ? .destructive : nil) {
                workspace.gitStatus.sheets.finish(sheetID)
                confirmation.action()
            }
            .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - Delete merged branches

struct IDEGitDeleteMergedSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitDeleteMergedRequest
    let sheetID: String
    @State private var selected: Set<String>

    init(request: IDEGitDeleteMergedRequest, sheetID: String) {
        self.request = request
        self.sheetID = sheetID
        _selected = State(initialValue: Set(request.candidates))
    }

    var body: some View {
        IDEGitSheetLayout(
            title: "Delete Merged Branches",
            subtitle: "These local branches are fully merged into \(request.base)."
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(request.candidates, id: \.self) { name in
                        Toggle(name, isOn: Binding(
                            get: { selected.contains(name) },
                            set: { if $0 { selected.insert(name) } else { selected.remove(name) } }
                        ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button("Delete \(selected.count)", role: .destructive) {
                let names = request.candidates.filter { selected.contains($0) }
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.deleteBranches(names)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(selected.isEmpty)
        }
    }
}

// MARK: - Stash

struct IDEGitStashSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitStashRequest
    let sheetID: String
    @State private var message = ""
    @State private var includeUntracked = true
    @State private var keepIndex = false
    @FocusState private var focused: Bool

    var body: some View {
        IDEGitSheetLayout(
            title: "Stash Changes",
            subtitle: request.branch.map { "Saves the changes on \($0) and restores a clean working tree." }
                ?? "Saves the changes and restores a clean working tree."
        ) {
            IDETextField(text: $message, placeholder: "Message (optional)", focused: $focused, onSubmit: stash)
            Toggle("Include untracked files", isOn: $includeUntracked)
            Toggle("Keep staged changes in the working tree", isOn: $keepIndex)
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button("Stash", action: stash)
                .keyboardShortcut(.defaultAction)
        }
        .onAppear { focused = true }
    }

    private func stash() {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        workspace.gitStatus.sheets.finish(sheetID)
        workspace.gitStatus.stashChanges(message: text, includeUntracked: includeUntracked, keepIndex: keepIndex)
    }
}

// MARK: - Reset

struct IDEGitResetSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitResetRequest
    let sheetID: String
    @State private var mode: GitResetMode = .mixed

    private static let descriptions: [GitResetMode: String] = [
        .soft: "Soft: keep every change, staged",
        .mixed: "Mixed: keep the changes in the working tree, unstaged",
        .hard: "Hard: discard every change since that commit (cannot be undone)",
        .keep: "Keep: keep local changes, refusing if the move would touch them"
    ]

    var body: some View {
        IDEGitSheetLayout(
            title: "Reset Current Branch",
            subtitle: "\(request.branch ?? "HEAD") → \(request.shortHash) \(request.subject)"
        ) {
            Picker("Mode", selection: $mode) {
                ForEach([GitResetMode.soft, .mixed, .hard, .keep], id: \.self) { option in
                    Text(Self.descriptions[option] ?? option.rawValue).tag(option)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if mode == .hard {
                Text("Uncommitted changes and the commits above \(request.shortHash) will be lost from this branch.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
            if !request.publishedOn.isEmpty {
                Text("The commits being removed are already on \(request.publishedOn.joined(separator: ", ")): a force push will be needed.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.gitConflict)
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button("Reset", role: mode == .hard ? .destructive : nil) {
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.reset(to: request.hash, mode: mode)
            }
            .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - New worktree

struct IDEGitNewWorktreeSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitNewWorktreeRequest
    let sheetID: String
    @State private var branch = ""
    @State private var startPoint: String
    @State private var folderText = ""
    @State private var folderEdited = false
    @State private var opensWindow = true

    init(request: IDEGitNewWorktreeRequest, sheetID: String) {
        self.request = request
        self.sheetID = sheetID
        _startPoint = State(initialValue: request.startPoint)
    }

    private var folder: URL { URL(fileURLWithPath: (folderText as NSString).expandingTildeInPath, isDirectory: true) }
    private var problem: String? {
        IDEGitWorktreeNaming.problem(branch: branch, folder: folder, repositoryRoot: request.repositoryRoot)
    }

    var body: some View {
        IDEGitSheetLayout(
            title: "New Worktree",
            subtitle: "Another working folder of this repository, on its own new branch. Your current files are not touched."
        ) {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                IDETextField(text: $branch, placeholder: "New branch name", font: IDEAppearance.Typography.body)
                    .onChange(of: branch) { updateFolder() }
                IDETextField(text: $startPoint, placeholder: "Start from (branch, tag or commit)", font: IDEAppearance.Typography.body)
                HStack {
                    IDETextField(text: $folderText, placeholder: "Folder", font: IDEAppearance.Typography.monoSmall)
                        .onChange(of: folderText) { if folder.path != IDEGitWorktreeNaming.defaultFolder(repositoryRoot: request.repositoryRoot, branch: branch).path { folderEdited = true } }
                    Button("Choose…") { chooseParent() }
                }
                Toggle("Open it in a new window", isOn: $opensWindow)
                if let problem, !branch.isEmpty {
                    Text(problem)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.error)
                }
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button("Create") {
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.addWorktree(branch: branch, startPoint: startPoint, folder: folder, open: opensWindow)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(problem != nil)
        }
        .onAppear { updateFolder() }
    }

    private func updateFolder() {
        guard !folderEdited else { return }
        folderText = IDEGitWorktreeNaming.defaultFolder(repositoryRoot: request.repositoryRoot, branch: branch).path
    }

    private func chooseParent() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder the worktree goes in."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let leaf = IDEGitWorktreeNaming.defaultFolder(repositoryRoot: request.repositoryRoot, branch: branch).lastPathComponent
        folderText = parent.appendingPathComponent(leaf, isDirectory: true).path
        folderEdited = true
    }
}

// MARK: - Undo

/// What undoing an operation would do, or why it cannot be done; a blocked one can still be recovered
/// into a new branch.
struct IDEGitUndoSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitUndoRequest
    let sheetID: String

    private var assessment: GitUndoAssessment { request.assessment }

    var body: some View {
        IDEGitSheetLayout(
            title: "Undo \(request.record.title)?",
            subtitle: IDEGitUndoPresentation.when(request.record.date)
        ) {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                ForEach(IDEGitUndoPresentation.lines(for: assessment), id: \.self) { line in
                    Text(line)
                        .font(IDEAppearance.Typography.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(assessment.blockers, id: \.self) { blocker in
                    Label(blocker, systemImage: "xmark.octagon")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(assessment.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.gitConflict)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !assessment.isAvailable, request.record.recoveryPoint != nil {
                    Text("You can still keep the old state: Recover as New Branch puts a branch at \(request.record.recoveryPoint.map { String($0.prefix(7)) } ?? "") and changes nothing else.")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            if request.record.recoveryPoint != nil {
                Button("Recover as New Branch…") {
                    workspace.gitStatus.sheets.finish(sheetID)
                    workspace.gitStatus.requestRecoveryBranch(for: request.record)
                }
            }
            Button("Undo") {
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.performUndo(request.record)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!assessment.isAvailable)
        }
    }
}

// MARK: - Visual operations

/// The consequences of a merge, rebase, cherry-pick or branch move, before it runs.
struct IDEGitOperationSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitOperationRequest
    let sheetID: String

    private var summary: IDEGitOperationSummary { request.summary }

    var body: some View {
        IDEGitSheetLayout(title: summary.title, subtitle: subtitle) {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                ForEach(summary.facts, id: \.self) { fact in
                    Text(fact)
                        .font(IDEAppearance.Typography.body)
                        .foregroundStyle(IDEAppearance.ColorToken.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !request.preview.commits.isEmpty { commitList("Commits", request.preview.commits, total: request.preview.commitCount) }
                if !request.preview.droppedCommits.isEmpty {
                    commitList("Left behind", request.preview.droppedCommits, total: request.preview.droppedCount)
                }
                ForEach(summary.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(summary.isDestructive ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.gitConflict)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !summary.conflictFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(summary.conflictFiles, id: \.self) { file in
                            Text(file)
                                .font(IDEAppearance.Typography.monoSmall)
                                .foregroundStyle(IDEAppearance.ColorToken.gitConflict)
                        }
                    }
                    .padding(.leading, IDEAppearance.Spacing.md)
                }
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button(summary.confirmTitle, role: summary.isDestructive ? .destructive : nil) {
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.perform(request.preview)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!summary.canConfirm)
        }
    }

    private var subtitle: String {
        let preview = request.preview
        return "\(preview.sourceName) \(preview.sourceHash.prefix(7)) → \(preview.destinationName) \(preview.destinationHash.prefix(7))"
    }

    private func commitList(_ title: String, _ commits: [GitCommit], total: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) (\(total))")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            ForEach(commits.prefix(6)) { commit in
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    Text(commit.shortHash)
                        .font(IDEAppearance.Typography.monoSmall)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                    Text(commit.subject)
                        .font(IDEAppearance.Typography.body)
                        .lineLimit(1)
                }
            }
            if total > 6 {
                Text("and \(total - 6) more")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
    }
}

// MARK: - Interactive rebase

struct IDEGitRebaseSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitRebaseRequest
    let sheetID: String
    /// Oldest first, as git replays them; the list shows them newest first, as the log does.
    @State private var steps: [GitRebaseStep]

    init(request: IDEGitRebaseRequest, sheetID: String) {
        self.request = request
        self.sheetID = sheetID
        _steps = State(initialValue: request.steps)
    }

    private var plan: GitRebasePlan { GitRebasePlan(steps: steps) }
    private var problem: String? { plan.validationProblem() }
    private var isUnchanged: Bool { plan.changesNothing(originalOrder: request.steps.map(\.hash)) }

    var body: some View {
        IDEGitSheetLayout(
            title: "Interactively Rebase",
            subtitle: "Drag to reorder. The newest commit is at the top.",
            width: 620
        ) {
            List {
                ForEach(Array(steps.indices.reversed()), id: \.self) { index in
                    row(at: index)
                }
                .onMove { source, destination in
                    var shown = Array(steps.reversed())
                    shown.move(fromOffsets: source, toOffset: destination)
                    steps = shown.reversed()
                }
            }
            .frame(height: 220)
            IDEGitRebaseOutcomeView(before: request.steps, outcome: plan.outcome())
            if let problem {
                Text(problem)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            } else if !request.publishedOn.isEmpty {
                Text("Some of these commits are already on \(request.publishedOn.joined(separator: ", ")): a force push will be needed afterwards.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.gitConflict)
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            Button("Start Rebasing") {
                workspace.gitStatus.sheets.finish(sheetID)
                workspace.gitStatus.startInteractiveRebase(base: request.base, plan: plan)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(problem != nil || isUnchanged)
        }
    }

    private func row(at index: Int) -> some View {
        let step = steps[index]
        let headsGroup = [.pick, .reword, .edit].contains(step.action)
            && index + 1 < steps.count && [.squash, .fixup].contains(steps[index + 1].action)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Picker("", selection: Binding(
                    get: { steps[index].action },
                    set: { newAction in
                        steps[index].action = newAction
                        if newAction == .reword, steps[index].message == nil { steps[index].message = step.subject }
                    }
                )) {
                    ForEach(GitRebaseStep.Action.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Text(step.subject)
                    .lineLimit(1)
                    .strikethrough(step.action == .drop)
                    .foregroundStyle(step.action == .drop ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.foreground)
                Spacer(minLength: 0)
                Text(String(step.hash.prefix(7)))
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if step.action == .reword {
                IDETextField(text: Binding(
                    get: { steps[index].message ?? "" },
                    set: { steps[index].message = $0 }
                ), placeholder: "New message", font: IDEAppearance.Typography.caption)
            } else if headsGroup {
                IDETextField(text: Binding(
                    get: { steps[index].message ?? "" },
                    set: { steps[index].message = $0.isEmpty ? nil : $0 }
                ), placeholder: "Message of the combined commit (git's own if empty)", font: IDEAppearance.Typography.caption)
            }
        }
        .font(IDEAppearance.Typography.caption)
        .padding(.vertical, IDEAppearance.Spacing.xxs)
    }
}

/// The history before the rebase beside the history after it, newest first, so the effect of the
/// plan (squashed groups, dropped and reworded commits, a reorder) is visible before it starts.
struct IDEGitRebaseOutcomeView: View {
    let before: [GitRebaseStep]
    let outcome: GitRebaseOutcome

    var body: some View {
        HStack(alignment: .top, spacing: IDEAppearance.Spacing.md) {
            column("Before", rows: before.reversed().map { Row(id: $0.hash, text: $0.subject, tag: nil, kind: .plain) })
            Image(systemName: "arrow.right").foregroundStyle(IDEAppearance.ColorToken.muted).padding(.top, 20)
            column("After", rows: afterRows)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Result of the rebase: \(outcome.commits.count) commits, \(outcome.dropped.count) dropped")
    }

    private enum Kind { case plain, combined, reworded, edit, dropped }
    private struct Row: Identifiable {
        let id: String
        let text: String
        let tag: String?
        let kind: Kind
    }

    private var afterRows: [Row] {
        var rows = outcome.commits.reversed().map { commit -> Row in
            let kind: Kind = commit.isCombined ? .combined : commit.isReworded ? .reworded : commit.pausesForEdit ? .edit : .plain
            let tag: String? = commit.isCombined ? "\(commit.sources.count) → 1" : commit.isReworded ? "reworded" : commit.pausesForEdit ? "stops to edit" : nil
            return Row(id: commit.id, text: commit.subject, tag: tag, kind: kind)
        }
        rows += outcome.dropped.map { Row(id: "dropped-" + $0.hash, text: $0.subject, tag: "dropped", kind: .dropped) }
        return rows
    }

    private func column(_ title: String, rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(IDEAppearance.Typography.sidebarHeader)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            ForEach(rows.prefix(8)) { row in
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Circle().fill(color(row.kind)).frame(width: 6, height: 6)
                    Text(row.text)
                        .lineLimit(1)
                        .strikethrough(row.kind == .dropped)
                        .foregroundStyle(row.kind == .dropped ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.foreground)
                    if let tag = row.tag {
                        Text(tag).foregroundStyle(color(row.kind))
                    }
                }
                .font(IDEAppearance.Typography.caption)
            }
            if rows.count > 8 {
                Text("and \(rows.count - 8) more")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func color(_ kind: Kind) -> Color {
        switch kind {
        case .plain: IDEAppearance.ColorToken.muted
        case .combined, .reworded, .edit: IDEAppearance.ColorToken.gitModified
        case .dropped: IDEAppearance.ColorToken.error
        }
    }
}

// MARK: - Commit checks

struct IDEGitCommitChecksSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEGitCommitChecksRequest
    let sheetID: String
    @State private var name = ""
    @State private var email = ""

    private var hasBlocking: Bool { IDEGitCommitChecks.hasBlocking(request.findings) }
    private var needsAuthor: Bool { request.findings.contains { $0.kind == .authorMissing } }

    var body: some View {
        IDEGitSheetLayout(
            title: "Check Before Committing",
            subtitle: hasBlocking ? "Fix what blocks the commit first." : "Review these, or commit anyway.",
            width: 520
        ) {
            ForEach(request.findings) { finding in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: IDEAppearance.Spacing.xs) {
                        Image(systemName: finding.severity == .blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(finding.severity == .blocking ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.gitConflict)
                        Text(finding.title).font(IDEAppearance.Typography.tabLabel.weight(.semibold))
                    }
                    Text(finding.detail)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if finding.kind == .lineEndings {
                        Button("Convert to LF and Keep Them That Way") {
                            workspace.gitStatus.sheets.finish(sheetID)
                            workspace.gitStatus.normalizeLineEndings(paths: finding.paths) {
                                workspace.gitStatus.requestCommit(options: request.options)
                            }
                        }
                        .controlSize(.small)
                    }
                    if finding.kind == .codeAnalysis {
                        Button("Review Problems") {
                            workspace.gitStatus.sheets.finish(sheetID)
                            workspace.reviewCommitAnalysis(relativePaths: finding.paths)
                        }
                        .controlSize(.small)
                    }
                    if finding.kind == .detachedHead {
                        Button("New Branch…") {
                            workspace.gitStatus.sheets.finish(sheetID)
                            workspace.promptNewBranch()
                        }
                        .controlSize(.small)
                    }
                }
            }
            if needsAuthor {
                VStack(spacing: IDEAppearance.Spacing.xs) {
                    IDETextField(text: $name, placeholder: "Name")
                    IDETextField(text: $email, placeholder: "Email", font: IDEAppearance.Typography.monoSmall)
                }
            }
        } buttons: {
            Button("Cancel") { workspace.gitStatus.sheets.finish(sheetID) }
                .keyboardShortcut(.cancelAction)
            if needsAuthor {
                Button("Save for This Repository and Commit") {
                    workspace.gitStatus.sheets.finish(sheetID)
                    workspace.gitStatus.setAuthor(name: name, email: email) {
                        workspace.gitStatus.requestCommit(options: request.options)
                    }
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || !email.contains("@"))
            }
            if !hasBlocking {
                Button("Commit Anyway") {
                    workspace.gitStatus.sheets.finish(sheetID)
                    workspace.gitStatus.performCommit(message: request.message, options: request.options)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Clone

struct IDEGitCloneSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    @Bindable var model: IDEGitCloneModel
    let sheetID: String

    var body: some View {
        IDEGitSheetLayout(title: "Clone Repository", subtitle: "Copy a repository from a server to this Mac.", width: 520) {
            IDETextField(text: $model.url, placeholder: "https://github.com/owner/repo.git", font: IDEAppearance.Typography.monoSmall)
                .disabled(model.isWorking)
                .onChange(of: model.url) { model.urlDidChange() }
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Text("Into").foregroundStyle(IDEAppearance.ColorToken.muted)
                Text(model.parentDirectory.path)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Choose…") { chooseFolder() }
                    .disabled(model.isWorking)
            }
            .font(IDEAppearance.Typography.caption)
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Text("Folder name").foregroundStyle(IDEAppearance.ColorToken.muted)
                IDETextField(text: $model.name, placeholder: "repo", font: IDEAppearance.Typography.monoSmall)
                    .disabled(model.isWorking)
                    .onChange(of: model.name) { model.nameDidChange() }
            }
            .font(IDEAppearance.Typography.caption)
            Toggle("Clone submodules too", isOn: $model.recurseSubmodules)
                .disabled(model.isWorking)
            if model.isWorking {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    if let fraction = model.progress?.fraction {
                        ProgressView(value: fraction).frame(width: 140)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(model.progress?.phase ?? "Starting…")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                }
            }
            if let error = model.error {
                Text(error)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
                    .textSelection(.enabled)
            } else if let result = model.checkResult {
                Text(result)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.gitAdded)
            }
        } buttons: {
            Button("Test") { model.check() }
                .disabled(model.isWorking || model.url.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel") {
                model.cancel()
                workspace.gitStatus.sheets.finish(sheetID)
            }
            .keyboardShortcut(.cancelAction)
            Button("Clone") { model.clone() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canClone)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.parentDirectory
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { model.parentDirectory = url }
    }
}
