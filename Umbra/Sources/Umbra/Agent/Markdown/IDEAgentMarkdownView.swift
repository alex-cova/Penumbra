import SwiftUI

/// Markdown for the transcript: headings, lists, quotes, tables and fenced code, with inline styling.
/// A project file named in the prose is a link when that file exists; clicking it opens the file.
/// A code block can be copied, put at the editor's caret, or opened in a new tab.
struct IDEAgentMarkdownView: View {
    let text: String
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let blocks = IDEAgentMarkdown.parse(text)
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs + 2) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard let reference = IDEAgentFileLinks.reference(from: url) else { return .systemAction }
            Task { await workspace.agentEntry.openCitedFile(reference) }
            return .handled
        })
    }

    /// Prose with file citations turned into links. `tint` is what paints a link; the surrounding
    /// words keep `foregroundStyle`.
    private func prose(_ text: String) -> some View {
        Text(linkedMarkdown(text)).tint(IDEAppearance.ColorToken.accent)
    }

    private func linkedMarkdown(_ text: String) -> AttributedString {
        let root = workspace.project.rootURL
        let linked = IDEAgentFileLinks.linkify(text) { path in
            guard let root else { return false }
            return IDEAgentFileLinks.resolve(path, under: root) != nil
        }
        var styled = IDEAgentFormat.markdown(linked)
        let citations = styled.runs.compactMap { run -> Range<AttributedString.Index>? in
            run.link?.scheme == IDEAgentFileLinks.scheme ? run.range : nil
        }
        for range in citations {
            styled[range].underlineStyle = .single
        }
        return styled
    }

    @ViewBuilder private func view(for block: IDEAgentMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            prose(text)
                .font(level <= 2 ? IDEAppearance.Typography.sectionHeader.weight(.bold) : IDEAppearance.Typography.body.weight(.semibold))
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .padding(.top, level <= 2 ? 4 : 2)
        case .paragraph(let text):
            prose(text)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)
                .fixedSize(horizontal: false, vertical: true)
        case .listItem(let marker, let indent, let text):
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
        case .code(let language, let code):
            IDEAgentCodeBlock(language: language, code: code)
        case .rule:
            Divider().overlay(IDEAppearance.ColorToken.border)
        case .table(let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(IDEAgentMarkdown.alignedTable(rows))
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .padding(IDEAppearance.Spacing.xs)
            }
            .background(IDEAppearance.ColorToken.editor)
            .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
        }
    }
}

/// A fenced code block with its actions.
private struct IDEAgentCodeBlock: View {
    let language: String?
    let code: String
    @Environment(IDEWorkspace.self) private var workspace
    @State private var didCopy = false
    @State private var highlighted: AttributedString?
    @State private var diagram: IDEAgentRichBlocks.Diagram?

    private struct RenderKey: Hashable {
        let code: String
        let language: String?
        let appearance: String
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
        .task(id: RenderKey(code: code, language: language, appearance: IDEAgentRichBlocks.appearanceKey)) {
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
        case .image(let image, let size) where IDEAgentRichBlocks.isMermaid(language):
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
