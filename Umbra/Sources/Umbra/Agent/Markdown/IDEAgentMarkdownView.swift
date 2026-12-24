import SwiftUI

/// Markdown for the transcript: headings, lists, quotes, tables and fenced code, with inline styling.
/// A project file named in the prose is a link when that file exists; clicking it opens the file.
/// A code block can be copied, put at the editor's caret, or opened in a new tab.
struct IDEAgentMarkdownView: View {
    let text: String
    /// The message is still arriving: lines that may be part of a table wait until they can be told apart
    /// from prose, and the code block still being written stays plain (`IDEAgentStreamingMarkdown`).
    var isStreaming = false
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let blocks = isStreaming ? IDEAgentStreamingMarkdown.parse(text) : IDEAgentMarkdown.parse(text)
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs + 2) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                IDEAgentMarkdownBlockView(
                    block: block, isLive: isStreaming && index == blocks.count - 1, isStreaming: isStreaming
                )
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(\.openURL, IDEAgentFileChips.openAction(workspace))
    }
}

/// One block of a message. A streaming message is parsed again on every flush and only its last block has
/// changed, so a block is a view of its own that is evaluated only when it differs: drawing one looks up each
/// file its prose names on disk and builds its attributed text.
struct IDEAgentMarkdownBlockView: View, Equatable {
    let block: IDEAgentMarkdownBlock
    /// The block still being written.
    let isLive: Bool
    /// Not read, only compared: when the message completes every block is drawn once more, so a file the
    /// message names that was written meanwhile becomes a link.
    let isStreaming: Bool
    @Environment(IDEWorkspace.self) private var workspace

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.block == rhs.block && lhs.isLive == rhs.isLive && lhs.isStreaming == rhs.isStreaming
    }

    var body: some View {
        // A view builder needs the `let`.
        // swiftlint:disable:next redundant_discardable_let
        let _ = IDEBodyDiagnostics.note("IDEAgentMarkdownBlockView")
        content
    }

    /// Prose with file citations turned into links. `tint` is what paints a link; the surrounding
    /// words keep `foregroundStyle`.
    private func prose(_ text: String) -> some View {
        chipText(linkedMarkdown(text)).tint(IDEAppearance.ColorToken.accent)
    }

    private func linkedMarkdown(_ text: String) -> AttributedString {
        let root = workspace.project.rootURL
        let linked = IDEAgentFileLinks.linkify(text) { path in
            guard let root else {
                return false
            }
            return IDEAgentFileLinks.resolve(path, under: root) != nil
        }
        return IDEAgentFormat.markdown(linked)
    }

    /// Whether a link leads to a file that exists in the project: a citation was already checked when it was
    /// linked, a Markdown destination is checked here. One that does not stays an ordinary link, and following
    /// it says so (`openCitedFile`).
    private func isProjectFile(_ url: URL) -> Bool {
        guard let reference = IDEAgentFileLinks.markdownReference(from: url) else {
            return false
        }
        if url.scheme == IDEAgentFileLinks.scheme {
            return true
        }
        guard let root = workspace.project.rootURL else {
            return false
        }
        return IDEAgentFileLinks.resolve(reference.path, under: root) != nil
    }

    private func chipText(_ styled: AttributedString) -> Text {
        IDEAgentFileChips.text(styled, isProjectFile: isProjectFile)
    }

    @ViewBuilder private var content: some View {
        switch block {
        case let .heading(level, text):
            prose(text)
                .font(level <= 2 ? IDEAppearance.Typography.sectionHeader.weight(.bold) : IDEAppearance.Typography.body.weight(.semibold))
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .padding(.top, level <= 2 ? 4 : 2)
        case .paragraph(let text):
            prose(text)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .fixedSize(horizontal: false, vertical: true)
        case let .listItem(marker, indent, text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(minWidth: 14, alignment: .trailing)
                prose(text)
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * 14)
        case .quote(let text):
            prose(text)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .padding(.leading, IDEAppearance.Spacing.sm)
                .overlay(alignment: .leading) {
                    Rectangle().fill(IDEAppearance.ColorToken.border).frame(width: 2)
                }
        case let .code(language, code):
            IDEAgentCodeBlock(language: language, code: code, isLive: isLive)
        case .rule:
            Divider().overlay(IDEAppearance.ColorToken.border)
        case .table(let table):
            IDEAgentMarkdownTableView(table: table, render: linkedMarkdown)
        }
    }
}

/// A fenced code block with its actions.
private struct IDEAgentCodeBlock: View {
    let language: String?
    let code: String
    /// The block is still being written (the last of a streaming message): it is not highlighted or drawn yet.
    var isLive = false
    @Environment(IDEWorkspace.self) private var workspace
    @State private var didCopy = false
    @State private var highlighted: AttributedString?
    @State private var diagram: IDEAgentRichBlocks.Diagram?

    private struct RenderKey: Hashable {
        let code: String
        let language: String?
        let appearance: String
        let isLive: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Text(language ?? "")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer(minLength: 0)
                action(didCopy ? "checkmark" : "doc.on.doc", help: "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                }
                action("text.insert", help: "Insert at the Caret") { _ = workspace.agentBridge.agentInsertAtCaret(code) }
                action("plus.rectangle.on.rectangle", help: "Open in a New Tab") {
                    workspace.agentBridge.agentOpenText(title: language.map { "Snippet (\($0))" } ?? "Snippet", text: code)
                }
            }
            .padding(.horizontal, IDEAppearance.Spacing.xs)
            .padding(.top, 2)
            content
        }
        .background(IDEAppearance.ColorToken.editor)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
        .task(id: RenderKey(code: code, language: language, appearance: IDEAgentRichBlocks.appearanceKey, isLive: isLive)) {
            if isLive {
                return
            }
            if IDEAgentRichBlocks.isMermaid(language) {
                diagram = await IDEAgentRichBlocks.diagram(code)
            } else {
                highlighted = await IDEAgentRichBlocks.highlight(code, language: language)
            }
        }
    }

    /// A diagram for a mermaid fence; otherwise the code, in the editor theme's colours once they are
    /// ready. A diagram that cannot be drawn falls back to its source with the reason.
    @ViewBuilder private var content: some View {
        switch diagram {
        case let .image(image, size) where IDEAgentRichBlocks.isMermaid(language):
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(size, contentMode: .fit)
                .frame(maxWidth: size.width)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(IDEAppearance.Spacing.xs)
        case .failed(let message) where IDEAgentRichBlocks.isMermaid(language):
            codeText
            Text("The diagram could not be drawn: \(message)")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.error)
                .padding(.horizontal, IDEAppearance.Spacing.xs)
                .padding(.bottom, IDEAppearance.Spacing.xs)
        default:
            codeText
        }
    }

    private var codeText: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Group {
                if let highlighted {
                    Text(highlighted)
                } else {
                    Text(code).foregroundStyle(IDEAppearance.ColorToken.foreground)
                }
            }
            .font(IDEAppearance.Typography.mono)
            .padding(IDEAppearance.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func action(_ symbol: String, help: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: IDEAppearance.IconSize.toolbarGlyph - 2))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// How a link to a project file is drawn and followed, in a reply and in the user's own message.
@MainActor enum IDEAgentFileChips {
    /// A link to a project file reads as a small button: a document icon and the label on a tinted
    /// background, no underline. Web links stay ordinary links. The icon is a piece of the line, so it sits on
    /// the baseline with the words around it (a `Text` cannot round the background or take hover or focus,
    /// so the message's Files menu is the keyboard route to these links).
    static func text(_ styled: AttributedString, isProjectFile: (URL) -> Bool) -> Text {
        var pieces: [Text] = []
        var plain = AttributedString()
        func flush() {
            if !plain.characters.isEmpty { pieces.append(Text(plain)) }
            plain = AttributedString()
        }
        for run in styled.runs {
            var piece = AttributedString(styled[run.range])
            if let url = run.link, isProjectFile(url) {
                flush()
                piece.backgroundColor = IDEAppearance.ColorToken.accent.opacity(0.12)
                piece.underlineStyle = nil
                pieces.append(Text(Image(systemName: "doc.text")).foregroundStyle(IDEAppearance.ColorToken.accent))
                pieces.append(Text(" "))
                pieces.append(Text(piece))
            } else {
                plain.append(piece)
            }
        }
        flush()
        return pieces.reduce(Text("")) { joined, next in
            let key: LocalizedStringKey = "\(joined)\(next)"
            return Text(key)
        }
    }

    /// Following a link: a project file opens in the editor beside the chat, a web link goes to the system,
    /// and a relative path that is not a project file is dropped rather than handed to macOS (error -50).
    static func openAction(_ workspace: IDEWorkspace) -> OpenURLAction {
        OpenURLAction { url in
            guard let reference = IDEAgentFileLinks.markdownReference(from: url) else {
                return url.scheme == nil || url.isFileURL || url.scheme == IDEAgentFileLinks.scheme ? .discarded : .systemAction
            }
            Task { await workspace.agentEntry.openCitedFile(reference) }
            return .handled
        }
    }

    /// Whether `url` leads to a file that exists in the project.
    static func isProjectFile(_ url: URL, in workspace: IDEWorkspace) -> Bool {
        guard let reference = IDEAgentFileLinks.markdownReference(from: url) else {
            return false
        }
        if url.scheme == IDEAgentFileLinks.scheme {
            return true
        }
        guard let root = workspace.project.rootURL else {
            return false
        }
        return IDEAgentFileLinks.resolve(reference.path, under: root) != nil
    }
}
