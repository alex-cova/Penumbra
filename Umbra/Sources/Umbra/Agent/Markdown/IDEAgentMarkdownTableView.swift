import AppKit
import SwiftUI

/// A Markdown table drawn as a grid: a distinct header, row separators, columns sized to their content
/// within the width the chat has, wrapped cells, and a horizontal scroll only when the columns cannot fit.
/// Cells are drawn by `render`, the same inline Markdown the prose uses, so code, emphasis and links work.
struct IDEAgentMarkdownTableView: View {
    let table: IDEAgentMarkdownTable
    let render: (String) -> AttributedString

    @State private var availableWidth: CGFloat = 0
    @State private var didCopy = false

    var body: some View {
        let numeric = (0..<table.columnCount).map { column in
            IDEAgentTableColumns.isNumeric(table.rows.map { $0[column] })
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Button(action: copy) {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.system(size: IDEAppearance.IconSize.toolbarGlyph - 2))
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy Table as Markdown")
                .accessibilityLabel("Copy table")
            }
            ScrollView(.horizontal, showsIndicators: true) {
                IDEAgentTableLayout(columns: table.columnCount, available: availableWidth, numeric: numeric) {
                    ForEach(Array(table.header.enumerated()), id: \.offset) { column, text in
                        cell(text, column: column, row: nil, isNumeric: numeric[column])
                    }
                    ForEach(Array(table.rows.enumerated()), id: \.offset) { row, values in
                        ForEach(Array(values.enumerated()), id: \.offset) { column, text in
                            cell(text, column: column, row: row, isNumeric: numeric[column])
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                        .strokeBorder(IDEAppearance.ColorToken.border, lineWidth: 0.5))
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            // Nothing is drawn until the width is known, so a table does not appear at its natural width and snap.
            .opacity(availableWidth > 0 ? 1 : 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .contextMenu { Button("Copy Table as Markdown", action: copy) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Table, \(table.columnCount) columns, \(table.rows.count) rows")
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(table.source, forType: .string)
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
    }

    /// One cell; `row` is nil for the header. It fills the space the layout gives it, so the header's
    /// background and a row's separator reach the edges of the column.
    private func cell(_ text: String, column: Int, row: Int?, isNumeric: Bool) -> some View {
        let isHeader = row == nil
        let isLastRow = row == table.rows.count - 1
        let alignment = Self.alignment(table.alignments[column], isNumeric: isNumeric)
        let label = Text(render(text))
        return (isNumeric ? label.monospacedDigit() : label)
            .font(isHeader ? IDEAppearance.Typography.body.weight(.semibold) : IDEAppearance.Typography.body)
            .foregroundStyle(IDEAppearance.ColorToken.foreground)
            .tint(IDEAppearance.ColorToken.accent)
            .multilineTextAlignment(alignment.text)
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.xs)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment.frame)
            .background(isHeader ? IDEAppearance.ColorToken.card : Color.clear)
            .overlay(alignment: .bottom) {
                if !isLastRow {
                    Rectangle().fill(IDEAppearance.ColorToken.border).frame(height: 0.5)
                }
            }
            .accessibilityLabel(isHeader ? text : "\(table.header[column]): \(text)")
            .accessibilityAddTraits(isHeader ? .isHeader : [])
    }

    /// The table's alignment for a column; a column of numbers with none given reads trailing.
    static func alignment(_ alignment: IDEAgentMarkdownTable.Alignment, isNumeric: Bool) -> (text: TextAlignment, frame: Alignment) {
        switch alignment {
        case .leading:
            (.leading, .leading)
        case .center:
            (.center, .center)
        case .trailing:
            (.trailing, .trailing)
        case .unset:
            isNumeric ? (.trailing, .trailing) : (.leading, .leading)
        }
    }
}

/// Places a table's cells, row by row, in columns whose widths come from `IDEAgentTableColumns`. The cells
/// are the layout's subviews in reading order, `columns` to a row.
struct IDEAgentTableLayout: Layout {
    var columns: Int
    /// The width the table may use; 0 before it is known (the columns then take their natural width).
    var available: CGFloat
    var numeric: [Bool]

    struct Metrics {
        var widths: [CGFloat]
        var heights: [CGFloat]
    }

    func makeCache(subviews: Subviews) -> Metrics? { nil }

    func updateCache(_ cache: inout Metrics?, subviews: Subviews) { cache = nil }

    private func metrics(_ subviews: Subviews, _ cache: inout Metrics?) -> Metrics {
        if let cache {
            return cache
        }
        var natural = [CGFloat](repeating: 0, count: columns)
        for (index, view) in subviews.enumerated() {
            natural[index % columns] = max(natural[index % columns], view.sizeThatFits(.unspecified).width)
        }
        let floors = (0..<columns).map { IDEAgentTableColumns.floor(natural: natural[$0], isNumeric: numeric[$0]) }
        let widths = IDEAgentTableColumns.widths(
            natural: natural, floors: floors, available: available > 0 ? available : .infinity).widths
        var heights = [CGFloat](repeating: 0, count: subviews.count / columns)
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(ProposedViewSize(width: widths[index % columns], height: nil))
            heights[index / columns] = max(heights[index / columns], size.height)
        }
        let result = Metrics(widths: widths, heights: heights)
        cache = result
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics?) -> CGSize {
        guard columns > 0, !subviews.isEmpty else {
            return .zero
        }
        let metrics = metrics(subviews, &cache)
        return CGSize(width: metrics.widths.reduce(0, +), height: metrics.heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics?) {
        guard columns > 0, !subviews.isEmpty else {
            return
        }
        let metrics = metrics(subviews, &cache)
        var y = bounds.minY
        for row in 0..<metrics.heights.count {
            var x = bounds.minX
            for column in 0..<columns {
                subviews[row * columns + column].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: metrics.widths[column], height: metrics.heights[row]))
                x += metrics.widths[column]
            }
            y += metrics.heights[row]
        }
    }
}
