import SwiftUI

/// Choose a message to go back to, and what to undo: the conversation, the files the agent changed
/// since, or both. The chosen message returns to the message field.
struct IDEAgentRewindSheet: View {
    let agent: IDEAgentController
    let request: IDEAgentRewindRequest
    let dismiss: () -> Void

    @State private var selectedID: UUID?
    @State private var scope: IDEAgentRewind.Scope = .both
    @State private var isWorking = false
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isListFocused: Bool
    @Environment(\.pinnedConversation) private var pinned
    @Environment(\.showConversation) private var showConversation

    private var chat: IDEAgentConversation { agent.shown(pinned) }
    private var targets: [IDEAgentRewindTarget] { chat.rewindTargets }
    private var selected: IDEAgentRewindTarget? { targets.first { $0.id == (selectedID ?? request.entryID ?? targets.first?.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            Text("Rewind")
                .font(IDEAppearance.Typography.sectionHeader)
            Text("Go back to just before one of your messages.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            if targets.isEmpty {
                Text("There is no earlier message to go back to. Messages from before the conversation was shortened cannot be reached.")
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(targets) { target in
                                row(target)
                                    .id(target.id)
                            }
                        }
                    }
                    .frame(minHeight: 120, maxHeight: 220)
                    .background(IDEAppearance.ColorToken.editor)
                    .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
                    .focusable()
                    .focused($isListFocused)
                    .focusEffectDisabled()
                    .onKeyPress(phases: [.down, .repeat]) { press in
                        handleListKey(press)
                    }
                    .onChange(of: selectedID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }

                VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                    ForEach(IDEAgentRewind.Scope.allCases, id: \.self) { option in
                        Button {
                            scope = option
                        } label: {
                            HStack(alignment: .top, spacing: IDEAppearance.Spacing.sm) {
                                Image(systemName: scope == option ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(scope == option ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.muted)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.title).font(IDEAppearance.Typography.body)
                                    Text(option.detail)
                                        .font(IDEAppearance.Typography.caption)
                                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if let selected, scope != .conversation, selected.files > 0 {
                    Label(
                        "\(selected.files) \(selected.files == 1 ? "file" : "files") the agent changed since will be put back. Files you edited afterwards are left as they are.",
                        systemImage: "exclamationmark.triangle")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Button("Fork from Here") {
                    guard let selected else { return }
                    let source = chat.id
                    let show = showConversation
                    Task {
                        let created = await agent.fork(source, before: selected.id, selecting: show == nil)
                        if let show, let created { show(created) }
                        dismiss()
                    }
                }
                .disabled(selected == nil || isWorking)
                .help("Continue from that point in a new tab and leave this chat as it is")
                Spacer()
                Button("Cancel", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Rewind") {
                    guard let selected else { return }
                    isWorking = true
                    Task {
                        await chat.rewind(to: selected.id, scope: scope)
                        agent.composerFocusRequest += 1
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || isWorking || chat.isRunning)
            }
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(width: 460)
        .onAppear {
            selectedID = request.entryID ?? targets.first?.id
            isListFocused = true
        }
    }

    private func handleListKey(_ press: KeyPress) -> KeyPress.Result {
        let ids = targets.map(\.id)
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            if let next = IDEListNeighbor.move(selectedID, in: ids, by: press.key == .downArrow ? 1 : -1) {
                selectedID = next
                isListFocused = true
            }
            return .handled
        case .return, .escape:
            typeahead.reset()
            return .ignored
        default:
            guard let character = IDEListTypeahead.character(from: press) else { return .ignored }
            if let id = IDEListTypeahead.match(
                query: typeahead.typed(character),
                in: ids,
                selected: selectedID,
                title: { id in targets.first { $0.id == id }?.text ?? "" }
            ) {
                selectedID = id
                isListFocused = true
            }
            return .handled
        }
    }

    private func row(_ target: IDEAgentRewindTarget) -> some View {
        let isSelected = target.id == selected?.id
        var parts: [String] = []
        if target.laterMessages > 0 { parts.append("\(target.laterMessages) later \(target.laterMessages == 1 ? "message" : "messages")") }
        if target.files > 0 { parts.append("\(target.files) \(target.files == 1 ? "file" : "files") changed") }
        let detail = parts.joined(separator: " · ")
        return Button {
            isListFocused = true
            selectedID = target.id
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(target.text)
                    .font(IDEAppearance.Typography.body)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !detail.isEmpty {
                    Text(detail)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
                }
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.xs)
            .background(IDERowFill(isSelected: isSelected))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
