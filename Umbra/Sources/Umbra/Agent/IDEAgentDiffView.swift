import SwiftUI

/// A unified diff, additions and removals tinted, in a box of bounded height so a large edit
/// doesn't push the buttons out of view.
struct IDEAgentDiffView: View {
    let diff: String
    /// The box's height cap; `nil` lets it grow to its content (the caller scrolls).
    var maxHeight: CGFloat? = 260
    /// Whether `---` / `+++` lines are a file header (the approval card's diff has one) and so not tinted.
    /// The Changes tab's diffs have none, and a removed line that starts with `--` is a removal.
    var hasFileHeader = true
    /// A side-by-side review supplies its viewport so short lines span the pane.
    var viewportWidth: CGFloat?

    private struct Line: Identifiable {
        let id: Int
        let text: String
        let tint: Color?
    }

    private var lines: [Line] {
        diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, raw in
            let text = String(raw)
            let tint = tint(for: text)
            return Line(id: index, text: text, tint: tint)
        }
    }

    private func tint(for text: String) -> Color? {
        if hasFileHeader, text.hasPrefix("+++") || text.hasPrefix("---") {
            return nil
        }
        if text.hasPrefix("+") {
            return Color.green.opacity(IDEAppearance.Opacity.tintWash)
        }
        if text.hasPrefix("-") {
            return Color.red.opacity(IDEAppearance.Opacity.tintWash)
        }
        return nil
    }

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(IDEAppearance.Typography.monoSmall)
                        .foregroundStyle(line.text.hasPrefix("@@") ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.foreground)
                        .fixedSize(horizontal: viewportWidth != nil, vertical: false)
                        .frame(minWidth: viewportWidth, maxWidth: .infinity, alignment: .leading)
                        .background(line.tint ?? .clear)
                }
            }
            .textSelection(.enabled)
            .padding(IDEAppearance.Spacing.xs)
        }
        .frame(maxHeight: maxHeight)
        .background(IDEAppearance.ColorToken.editor)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
    }
}
