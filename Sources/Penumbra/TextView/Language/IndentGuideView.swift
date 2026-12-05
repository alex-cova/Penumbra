@preconcurrency import AppKit
import Foundation

/// Vertical lines at each indentation level of the visible lines.
///
/// Like ``MethodSeparatorView`` this view spans the document and Core Graphics drawing is scoped to `dirtyRect`;
/// when Metal paints, `LayoutManager` replays ``guideFrames(clip:)`` into the canvas underlay. Work per call is
/// bounded by the rows inside `clip` (plus a few blank-line neighbours), never by document size, and the result
/// is cached until the text, the clip rows or the geometry change.
final class IndentGuideView: EditorView {
    weak var lineManager: LineManager?
    var stringView: StringView? { didSet { cache = nil } }
    var textContainerInsetTop: CGFloat = 0 { didSet { invalidateGeometry(oldValue != textContainerInsetTop) } }
    /// Content-space x where column 0 of the text starts.
    var originX: CGFloat = 0 { didSet { invalidateGeometry(oldValue != originX) } }
    /// Width of one indentation level in points (`tabWidth` columns).
    var levelWidth: CGFloat = 0 { didSet { invalidateGeometry(oldValue != levelWidth) } }
    /// Columns per level, for converting leading whitespace (a tab counts as this many columns).
    var tabWidth: Int = 4 { didSet { if tabWidth != oldValue { cache = nil; needsDisplay = true } } }
    var guideColor: NSColor = .separatorColor { didSet { needsDisplay = true } }
    var guideWidth: CGFloat = 1 { didSet { invalidateGeometry(oldValue != guideWidth) } }

    private struct Cache {
        var generation: UInt64
        var firstRow: Int
        var lastRow: Int
        var levels: [Int]
    }
    private var cache: Cache?

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func invalidateGeometry(_ changed: Bool) {
        if changed { needsDisplay = true }
    }

    func guideFrames(clip: CGRect) -> [CGRect] {
        guard let lineManager, let stringView, levelWidth > 0, tabWidth > 0, guideWidth > 0, lineManager.lineCount > 0 else {
            return []
        }
        let lineCount = lineManager.lineCount
        let firstRow = max(0, lineManager.row(containingYOffset: clip.minY - textContainerInsetTop) ?? 0)
        let lastRow = min(lineCount - 1, lineManager.row(containingYOffset: clip.maxY - textContainerInsetTop) ?? (lineCount - 1))
        guard firstRow <= lastRow else { return [] }

        let levels = rowLevels(firstRow: firstRow, lastRow: lastRow, lineManager: lineManager, stringView: stringView)
        var rows: [IndentGuideGeometry.Row] = []
        rows.reserveCapacity(levels.count)
        for (offset, level) in levels.enumerated() {
            let row = firstRow + offset
            let height = lineManager.lineInfo(atRow: row).lineHeight
            guard height > 0 else { continue } // folded away
            rows.append(.init(y: lineManager.yPosition(ofRow: row) + textContainerInsetTop, height: height, level: level))
        }
        return IndentGuideGeometry.frames(rows: rows, originX: originX, levelWidth: levelWidth, thickness: guideWidth, clip: clip)
    }

    private func rowLevels(firstRow: Int, lastRow: Int, lineManager: LineManager, stringView: StringView) -> [Int] {
        if let cache, cache.generation == stringView.contentGeneration, cache.firstRow == firstRow, cache.lastRow == lastRow {
            return cache.levels
        }
        var indents: [Int?] = [] // nil for a blank row
        for row in firstRow ... lastRow {
            let range = lineManager.contentRange(atRow: row)
            let probe = NSRange(location: range.location, length: min(range.length, 256))
            indents.append(IndentGuideGeometry.indentColumns(of: stringView.substring(in: probe) ?? "", tabWidth: tabWidth,
                                                              isWholeLine: range.length <= 256))
        }
        let levels = IndentGuideGeometry.levels(indents: indents, tabWidth: tabWidth)
        cache = Cache(generation: stringView.contentGeneration, firstRow: firstRow, lastRow: lastRow, levels: levels)
        return levels
    }

    override func draw(_ dirtyRect: CGRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let frames = guideFrames(clip: dirtyRect)
        guard !frames.isEmpty else { return }
        context.setFillColor(guideColor.cgColor)
        for frame in frames { context.fill(frame) }
    }
}

/// The pure part of indentation guides: indentation of a line, levels for blank lines, and the vertical rects.
enum IndentGuideGeometry {
    struct Row: Equatable {
        var y: CGFloat
        var height: CGFloat
        var level: Int
    }

    /// Columns of leading whitespace in `text` (a tab is `tabWidth` columns), or `nil` when the line is blank
    /// (only whitespace, and `isWholeLine`).
    static func indentColumns(of text: String, tabWidth: Int, isWholeLine: Bool) -> Int? {
        var columns = 0
        for character in text {
            if character == " " { columns += 1 } else if character == "\t" { columns += tabWidth } else { return columns }
        }
        return isWholeLine ? nil : columns
    }

    /// Indentation level of each row. A blank row takes the smaller level of the nearest non-blank rows above and
    /// below, so a guide runs through blank lines inside a block and stops at its end. At the window's edges the
    /// one neighbour that exists is used (there is no way to see further without reading outside the window).
    static func levels(indents: [Int?], tabWidth: Int) -> [Int] {
        var previous: [Int?] = Array(repeating: nil, count: indents.count)
        var last: Int?
        for (index, indent) in indents.enumerated() {
            if let indent { last = indent }
            previous[index] = last
        }
        var next: [Int?] = Array(repeating: nil, count: indents.count)
        last = nil
        for index in indents.indices.reversed() {
            if let indent = indents[index] { last = indent }
            next[index] = last
        }
        return indents.indices.map { index in
            if let indent = indents[index] { return indent / tabWidth }
            switch (previous[index], next[index]) {
            case let (above?, below?): return min(above, below) / tabWidth
            case let (above?, nil): return above / tabWidth
            case let (nil, below?): return below / tabWidth
            case (nil, nil): return 0
            }
        }
    }

    /// One rect per run of consecutive rows that all reach a level, per level, clipped to `clip`. Level `k` draws at
    /// `originX + (k - 1) * levelWidth`, so a line indented one level has one guide at column 0.
    static func frames(rows: [Row], originX: CGFloat, levelWidth: CGFloat, thickness: CGFloat, clip: CGRect) -> [CGRect] {
        guard let deepest = rows.map(\.level).max(), deepest > 0, levelWidth > 0 else { return [] }
        var frames: [CGRect] = []
        for level in 1 ... deepest {
            let x = originX + CGFloat(level - 1) * levelWidth
            guard x + thickness >= clip.minX, x <= clip.maxX else { continue }
            var runTop: CGFloat?
            var runBottom: CGFloat = 0
            func flush() {
                if let top = runTop {
                    let rect = CGRect(x: x, y: top, width: thickness, height: runBottom - top).intersection(clip)
                    if !rect.isNull, rect.height > 0 { frames.append(rect) }
                    runTop = nil
                }
            }
            for row in rows {
                if row.level >= level {
                    if runTop != nil, abs(row.y - runBottom) > 0.5 { flush() }
                    if runTop == nil { runTop = row.y }
                    runBottom = row.y + row.height
                } else {
                    flush()
                }
            }
            flush()
        }
        return frames
    }
}
