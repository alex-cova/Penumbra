import SwiftUI

/// The commit message, the commit options menu and the Commit / Commit & Push buttons. The Changes
/// tab shows it compact (one growing field); the Git workspace shows a subject line and a
/// description. Both edit `gitStatus.commitMessage`, so a draft survives moving between them.
struct IDEGitCommitComposer: View {
    enum Style {
        /// One field of two to five lines.
        case compact
        /// A subject line with a length hint, and a description under it.
        case subjectAndBody
    }

    @Bindable var gitStatus: IDEGitStatusModel
    var style: Style = .compact
    /// Focus of the first field (the message, or the subject).
    var focus: FocusState<Bool>.Binding
    /// ↓ in the first field: the host moves into its file list. Returns whether it did.
    var onArrowDown: () -> Bool = { false }
    /// Esc in the first field.
    var onEscape: () -> Void = {}

    @FocusState private var bodyFocused: Bool

    static func hasCommitContent(_ gitStatus: IDEGitStatusModel) -> Bool {
        gitStatus.commitOptions.amend || gitStatus.changes.contains { $0.staged != nil && $0.staged != .conflicted }
    }

    private var hasCommitContent: Bool { Self.hasCommitContent(gitStatus) }

    private var canCommit: Bool {
        guard !gitStatus.isBusy, hasCommitContent else { return false }
        switch style {
        case .compact:
            return !gitStatus.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .subjectAndBody:
            return !IDEGitCommitMessageParts(message: gitStatus.commitMessage).subject
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitCommitComposer")
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Text("Commit message")
                    .font(IDEAppearance.Typography.sectionHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .lineLimit(1)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                if style == .subjectAndBody { subjectCounter }
                commitOptionsMenu
            }
            switch style {
            case .compact:
                messageField
            case .subjectAndBody:
                subjectField
                descriptionField
            }
            commitRow
                .padding(.top, IDEAppearance.Spacing.xs)
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.top, IDEAppearance.Spacing.xs)
        .padding(.bottom, IDEAppearance.Spacing.sm)
    }

    // MARK: Fields

    private var messageField: some View {
        TextField(
            "Commit message",
            text: $gitStatus.commitMessage,
            prompt: Text("Describe your changes").foregroundStyle(IDEAppearance.ColorToken.muted),
            axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(IDEAppearance.Typography.body)
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .lineLimit(2...5)
        .focused(focus)
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            if canCommit { gitStatus.commit() }
            return .handled
        }
        .onKeyPress(.downArrow) { onArrowDown() ? .handled : .ignored }
        .onKeyPress(.escape) {
            onEscape()
            return .handled
        }
        .modifier(FieldChrome(isFocused: focus.wrappedValue))
        .accessibilityLabel("Commit message")
        .accessibilityHint("Press Command-Return to commit staged changes")
    }

    private var subjectBinding: Binding<String> {
        Binding(
            get: { IDEGitCommitMessageParts(message: gitStatus.commitMessage).subject },
            set: { text in
                var parts = IDEGitCommitMessageParts(message: gitStatus.commitMessage)
                parts.subject = text
                gitStatus.commitMessage = parts.message
            }
        )
    }

    private var bodyBinding: Binding<String> {
        Binding(
            get: { IDEGitCommitMessageParts(message: gitStatus.commitMessage).body },
            set: { text in
                var parts = IDEGitCommitMessageParts(message: gitStatus.commitMessage)
                parts.body = text
                gitStatus.commitMessage = parts.message
            }
        )
    }

    private var subjectField: some View {
        TextField("Subject", text: subjectBinding, prompt: Text("Summary (required)").foregroundStyle(IDEAppearance.ColorToken.muted))
            .textFieldStyle(.plain)
            .font(IDEAppearance.Typography.body)
            .foregroundStyle(IDEAppearance.ColorToken.foreground)
            .focused(focus)
            .onSubmit { bodyFocused = true }
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard press.modifiers.contains(.command) else { return .ignored }
                if canCommit { gitStatus.commit() }
                return .handled
            }
            .onKeyPress(.downArrow) { onArrowDown() ? .handled : .ignored }
            .onKeyPress(.escape) {
                onEscape()
                return .handled
            }
            .modifier(FieldChrome(isFocused: focus.wrappedValue))
            .accessibilityLabel("Commit summary")
            .accessibilityHint("Press Command-Return to commit staged changes")
    }

    private var descriptionField: some View {
        TextField("Description", text: bodyBinding, prompt: Text("Description").foregroundStyle(IDEAppearance.ColorToken.muted), axis: .vertical)
            .textFieldStyle(.plain)
            .font(IDEAppearance.Typography.body)
            .foregroundStyle(IDEAppearance.ColorToken.foreground)
            .lineLimit(3...8)
            .focused($bodyFocused)
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard press.modifiers.contains(.command) else { return .ignored }
                if canCommit { gitStatus.commit() }
                return .handled
            }
            .modifier(FieldChrome(isFocused: bodyFocused))
            .accessibilityLabel("Commit description")
    }

    /// 50 and 72 are the lengths tools and reviewers expect of a subject.
    @ViewBuilder
    private var subjectCounter: some View {
        let parts = IDEGitCommitMessageParts(message: gitStatus.commitMessage)
        if !parts.subject.isEmpty {
            Text("\(parts.subject.count)")
                .font(IDEAppearance.Typography.tabLabel.monospacedDigit())
                .foregroundStyle(Self.color(for: parts.subjectLength))
                .help("Subject length. Over 50 is long; over 72 is cut off by many tools.")
                .accessibilityLabel("Subject length \(parts.subject.count)")
        }
    }

    private static func color(for length: IDEGitCommitMessageParts.SubjectLength) -> Color {
        switch length {
        case .fine: IDEAppearance.ColorToken.muted
        case .long: IDEAppearance.ColorToken.gitModified
        case .tooLong: IDEAppearance.ColorToken.error
        }
    }

    private struct FieldChrome: ViewModifier {
        let isFocused: Bool

        func body(content: Content) -> some View {
            content
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, IDEAppearance.Spacing.snug)
                .background {
                    RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                        .fill(IDEAppearance.ColorToken.editor)
                        .strokeBorder(
                            isFocused ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.border,
                            lineWidth: 1
                        )
                }
        }
    }

    // MARK: Buttons

    private var commitRow: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Button(action: gitStatus.commit) {
                Text(gitStatus.commitOptions.amend ? "Amend" : "Commit")
                    .fixedSize()
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(IDEAppearance.ColorToken.accent)
            .help(hasCommitContent ? "Commit the staged files (⌘↩)" : "Stage files to commit them")

            Button(action: commitAndPush) {
                ViewThatFits(in: .horizontal) {
                    Text("Commit & Push…")
                        .fixedSize()
                    Image(systemName: "arrow.up.circle")
                }
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Commit and Push…")
            .help("Commit, then open the push dialog (⌥⌘K)")
            .keyboardShortcut("k", modifiers: [.command, .option])
        }
        .disabled(!canCommit)
    }

    private func commitAndPush() {
        var options = gitStatus.commitOptions
        options.pushAfter = true
        gitStatus.requestCommit(options: options)
    }

    /// Amend, sign-off, hooks, recent messages and the fixup!/squash! prefixes.
    private var commitOptionsMenu: some View {
        IDEIconMenu(
            systemImage: "checklist",
            help: "Commit options: amend, sign off, hooks, recent messages",
            isActive: gitStatus.commitOptions.amend || gitStatus.commitOptions.signoff || gitStatus.commitOptions.skipHooks
        ) {
            Toggle("Amend Last Commit", isOn: Binding(
                get: { gitStatus.commitOptions.amend },
                set: { gitStatus.setAmend($0) }
            ))
            Toggle("Sign Off", isOn: Binding(
                get: { gitStatus.commitOptions.signoff },
                set: { gitStatus.commitOptions.signoff = $0 }
            ))
            Toggle("Skip Hooks (--no-verify)", isOn: Binding(
                get: { gitStatus.commitOptions.skipHooks },
                set: { gitStatus.commitOptions.skipHooks = $0 }
            ))
            Toggle("Analyze Code Before Commit", isOn: Binding(
                get: { gitStatus.analyzesCodeBeforeCommit },
                set: { gitStatus.analyzesCodeBeforeCommit = $0 }
            ))
            .help("Inspect the staged Java files with the active inspection profile and warn about errors and warnings")
            Divider()
            Menu("Recent Messages") {
                ForEach(gitStatus.recentCommitMessages, id: \.self) { message in
                    Button(message.split(separator: "\n").first.map(String.init) ?? message) {
                        gitStatus.commitMessage = message
                    }
                }
            }
            .disabled(gitStatus.recentCommitMessages.isEmpty)
            Menu("Prefix with fixup!, squash! or amend!") {
                ForEach(gitStatus.prefixCandidates) { commit in
                    Menu("\(commit.shortHash) \(commit.subject)") {
                        Button("fixup!") { gitStatus.applyCommitPrefix("fixup", to: commit) }
                        Button("squash!") { gitStatus.applyCommitPrefix("squash", to: commit) }
                        Button("amend!") { gitStatus.applyCommitPrefix("amend", to: commit) }
                    }
                }
            }
            .disabled(gitStatus.prefixCandidates.isEmpty)
        }
        .accessibilityLabel("Commit options")
    }
}
