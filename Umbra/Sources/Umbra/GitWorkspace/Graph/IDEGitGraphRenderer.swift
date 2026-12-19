import AppKit
import GitIntelligence

/// Measurements of the commit graph column. The workspace's table and the geometry tests share them.
struct IDEGitGraphMetrics: Equatable, Sendable {
    var laneWidth: CGFloat = 14
    var rowHeight: CGFloat = 38
    var nodeDiameter: CGFloat = 8
    var lineWidth: CGFloat = 1.5
    /// Lanes beyond this share the last column, so a repository with many parallel branches does not
    /// push the message column off the screen.
    var maximumLanes = 10

    static let standard = IDEGitGraphMetrics()

    func visibleLanes(_ laneCount: Int) -> Int { min(max(laneCount, 1), maximumLanes) }

    /// The width of the graph column for rows that need up to `laneCount` lanes.
    func width(forLaneCount laneCount: Int) -> CGFloat { CGFloat(visibleLanes(laneCount)) * laneWidth }

    func x(ofLane lane: Int) -> CGFloat { (CGFloat(min(max(lane, 0), maximumLanes - 1)) + 0.5) * laneWidth }
}

/// Draws one `GitGraphRow` with Core Graphics: straight lanes, curved joins between lanes and a node.
/// Pure over its inputs (no view, no theme lookup), so a table cell, a snapshot test and a future
/// export can all use it.
enum IDEGitGraphRenderer {
    /// The path of `segment` in a cell of `size`, with y growing downward from the cell's top.
    static func path(for segment: GitGraphSegment, size: CGSize, metrics: IDEGitGraphMetrics) -> CGPath {
        func y(_ anchor: GitGraphAnchor) -> CGFloat {
            switch anchor {
            case .top: 0
            case .center: size.height / 2
            case .bottom: size.height
            }
        }
        let start = CGPoint(x: metrics.x(ofLane: segment.fromLane), y: y(segment.fromAnchor))
        let end = CGPoint(x: metrics.x(ofLane: segment.toLane), y: y(segment.toAnchor))
        let path = CGMutablePath()
        path.move(to: start)
        if start.x == end.x {
            path.addLine(to: end)
        } else {
            let midY = (start.y + end.y) / 2
            path.addCurve(to: end, control1: CGPoint(x: start.x, y: midY), control2: CGPoint(x: end.x, y: midY))
        }
        return path
    }

    /// The node's circle, centred on the row's middle in the node's lane.
    static func nodeRect(for row: GitGraphRow, size: CGSize, metrics: IDEGitGraphMetrics) -> CGRect {
        CGRect(
            x: metrics.x(ofLane: row.nodeLane) - metrics.nodeDiameter / 2,
            y: size.height / 2 - metrics.nodeDiameter / 2,
            width: metrics.nodeDiameter, height: metrics.nodeDiameter
        )
    }

    /// Draws `row` into `context`, whose origin is the cell's top-left (flipped, as a table cell's is).
    /// `color` maps a lane colour index to a colour. A merge's node is hollow (its inside is `background`,
    /// which the row's selection tint changes), HEAD has a ring around its node, and the working-tree row's
    /// lines and node are dashed.
    static func draw(
        _ row: GitGraphRow, in context: CGContext, size: CGSize,
        metrics: IDEGitGraphMetrics = .standard, background: NSColor? = nil, color: (Int) -> NSColor
    ) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(metrics.lineWidth)
        context.setLineCap(.round)
        for segment in row.segments {
            context.saveGState()
            if row.isWorkingTree { context.setLineDash(phase: 0, lengths: [3, 3]) }
            context.addPath(path(for: segment, size: size, metrics: metrics))
            context.setStrokeColor(color(segment.colorIndex).cgColor)
            context.strokePath()
            context.restoreGState()
        }
        let node = nodeRect(for: row, size: size, metrics: metrics)
        let tint = color(row.colorIndex)
        if row.isWorkingTree {
            context.setStrokeColor(tint.cgColor)
            context.setLineDash(phase: 0, lengths: [2, 2])
            context.strokeEllipse(in: node.insetBy(dx: 0.75, dy: 0.75))
        } else if row.isMerge {
            // Hollow: the ring is the lane's colour, the inside the row's background so lines do not show through.
            context.setFillColor((background ?? .clear).cgColor)
            context.fillEllipse(in: node)
            context.setStrokeColor(tint.cgColor)
            context.strokeEllipse(in: node.insetBy(dx: 0.75, dy: 0.75))
        } else {
            context.setFillColor(tint.cgColor)
            context.fillEllipse(in: node)
        }
        if row.isHead {
            context.setStrokeColor(tint.cgColor)
            context.setLineWidth(1)
            context.strokeEllipse(in: node.insetBy(dx: -2.5, dy: -2.5))
        }
    }
}
