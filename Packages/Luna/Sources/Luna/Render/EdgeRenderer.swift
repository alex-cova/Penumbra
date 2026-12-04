import Foundation
import CoreGraphics

public class EdgeRenderer {

    let config: RenderConfig

    public init(config: RenderConfig = RenderConfig.shared) {
        self.config = config
    }

    public func drawEdgePath(
        points: [CGPoint],
        style: EdgeStyle,
        in context: CGContext,
        theme: DiagramTheme
    ) {
        guard points.count >= 2 else { return }

        let color = theme.edgeColor(for: style)
        let baseLineWidth = config.strokeWidthConnector
        let lineWidth = style.strokeWidth ?? (baseLineWidth * style.lineStyle.widthMultiplier)

        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        if let pattern = style.lineStyle.dashPattern {
            context.setLineDash(phase: 0, lengths: pattern)
        }

        strokeOrthogonal(points, in: context)
        context.strokePath()
        context.restoreGState()
    }

    /// Quarter-arc at a perpendicular bend: radius 8, or 6 when the shorter
    /// stub cannot hold 8. A hard corner remains when even 6 does not fit.
    private func strokeOrthogonal(_ points: [CGPoint], in context: CGContext) {
        context.move(to: points[0])
        guard points.count > 2 else {
            if points.count == 2 { context.addLine(to: points[1]) }
            return
        }
        for index in 1..<(points.count - 1) {
            let radius = orthogonalCornerRadius(from: points[index - 1], corner: points[index], to: points[index + 1])
            if radius > 0 {
                context.addArc(tangent1End: points[index], tangent2End: points[index + 1], radius: radius)
            } else {
                context.addLine(to: points[index])
            }
        }
        context.addLine(to: points[points.count - 1])
    }

    public func drawArrowHeads(
        points: [CGPoint],
        style: EdgeStyle,
        in context: CGContext,
        theme: DiagramTheme
    ) {
        guard points.count >= 2 else { return }

        let arrowColor = style.color != nil ? theme.edgeColor(for: style) : theme.effectiveArrow()
        let baseLineWidth = config.strokeWidthConnector
        let lineWidth = style.strokeWidth ?? (baseLineWidth * style.lineStyle.widthMultiplier)

        if style.targetArrow != .none {
            let p0 = points[points.count - 2]
            let p1 = points[points.count - 1]
            let angle = atan2(p1.y - p0.y, p1.x - p0.x)
            drawArrowHead(style.targetArrow, at: p1, angle: angle, lineWidth: lineWidth, color: arrowColor, in: context)
        }

        if style.sourceArrow != .none {
            let p0 = points[1]
            let p1 = points[0]
            let angle = atan2(p1.y - p0.y, p1.x - p0.x)
            drawArrowHead(style.sourceArrow, at: p1, angle: angle, lineWidth: lineWidth, color: arrowColor, in: context)
        }
    }

    private func drawArrowHead(
        _ style: ArrowHead,
        at point: CGPoint,
        angle: CGFloat,
        lineWidth: CGFloat,
        color: BMColor,
        in context: CGContext
    ) {
        let config = config
        let arrowWidth = config.arrowHeadWidth
        let arrowHeight = config.arrowHeadHeight

        context.saveGState()
        context.translateBy(x: point.x, y: point.y)
        context.rotate(by: angle)
        context.setFillColor(color.cgColor)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)

        switch style {
        case .none:
            break

        case .arrow:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: -arrowWidth, y: -arrowHeight / 2))
            path.addLine(to: CGPoint(x: -arrowWidth, y: arrowHeight / 2))
            path.closeSubpath()
            context.setLineJoin(.round)
            context.setLineWidth(0.75)
            context.addPath(path)
            context.drawPath(using: .fillStroke)

        case .open:
            context.move(to: CGPoint(x: -arrowWidth, y: -arrowHeight / 2))
            context.addLine(to: CGPoint(x: 0, y: 0))
            context.addLine(to: CGPoint(x: -arrowWidth, y: arrowHeight / 2))
            context.strokePath()

        case .circle:
            let circleSize = arrowHeight * 0.8
            context.addEllipse(in: CGRect(x: -circleSize - lineWidth, y: -circleSize / 2, width: circleSize, height: circleSize))
            context.fillPath()

        case .cross:
            let crossSize = arrowHeight * 0.4
            context.move(to: CGPoint(x: -crossSize * 2 - lineWidth, y: -crossSize))
            context.addLine(to: CGPoint(x: -lineWidth, y: crossSize))
            context.move(to: CGPoint(x: -crossSize * 2 - lineWidth, y: crossSize))
            context.addLine(to: CGPoint(x: -lineWidth, y: -crossSize))
            context.strokePath()

        case .diamond:
            let diamondWidth = arrowWidth * 1.2
            let diamondHeight = arrowHeight
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: -diamondWidth / 2, y: -diamondHeight / 2))
            path.addLine(to: CGPoint(x: -diamondWidth, y: 0))
            path.addLine(to: CGPoint(x: -diamondWidth / 2, y: diamondHeight / 2))
            path.closeSubpath()
            context.addPath(path)
            context.fillPath()
        }

        context.restoreGState()
    }
}

/// Radius of a quarter-arc at a perpendicular bend: 8 when both stubs can
/// hold it, 6 when the shorter stub is at least 6, otherwise a hard corner.
func orthogonalCornerRadius(from start: CGPoint, corner: CGPoint, to end: CGPoint) -> CGFloat {
    let incoming = CGPoint(x: corner.x - start.x, y: corner.y - start.y)
    let outgoing = CGPoint(x: end.x - corner.x, y: end.y - corner.y)
    let incomingLength = hypot(incoming.x, incoming.y)
    let outgoingLength = hypot(outgoing.x, outgoing.y)
    guard incomingLength > 0.5, outgoingLength > 0.5 else { return 0 }
    let cosine = (incoming.x * outgoing.x + incoming.y * outgoing.y) / (incomingLength * outgoingLength)
    guard abs(cosine) < 0.15 else { return 0 }
    let room = min(incomingLength, outgoingLength)
    if room >= 8 { return 8 }
    if room >= 6 { return 6 }
    return 0
}

/// Samples the same quarter-arcs `EdgeRenderer` strokes, so a polyline
/// encoder matches the CoreGraphics path without changing the layout points.
func roundedOrthogonalPolyline(_ points: [CGPoint], samples: Int = 8) -> [CGPoint] {
    guard points.count > 2 else { return points }
    var out: [CGPoint] = [points[0]]
    let steps = max(samples, 1)
    for index in 1..<(points.count - 1) {
        let radius = orthogonalCornerRadius(from: points[index - 1], corner: points[index], to: points[index + 1])
        guard radius > 0 else {
            out.append(points[index])
            continue
        }
        let previous = points[index - 1]
        let corner = points[index]
        let next = points[index + 1]
        let incomingLength = hypot(corner.x - previous.x, corner.y - previous.y)
        let outgoingLength = hypot(next.x - corner.x, next.y - corner.y)
        let incoming = CGPoint(x: (corner.x - previous.x) / incomingLength, y: (corner.y - previous.y) / incomingLength)
        let outgoing = CGPoint(x: (next.x - corner.x) / outgoingLength, y: (next.y - corner.y) / outgoingLength)
        let startTangent = CGPoint(x: corner.x - incoming.x * radius, y: corner.y - incoming.y * radius)
        let endTangent = CGPoint(x: corner.x + outgoing.x * radius, y: corner.y + outgoing.y * radius)
        let center = CGPoint(x: startTangent.x + outgoing.x * radius, y: startTangent.y + outgoing.y * radius)
        let startAngle = atan2(startTangent.y - center.y, startTangent.x - center.x)
        let endAngle = atan2(endTangent.y - center.y, endTangent.x - center.x)
        var sweep = endAngle - startAngle
        while sweep > .pi { sweep -= 2 * .pi }
        while sweep < -.pi { sweep += 2 * .pi }
        if abs(sweep) > .pi * 0.75 {
            sweep += sweep > 0 ? -2 * .pi : 2 * .pi
        }
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let angle = startAngle + sweep * t
            out.append(CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
        }
    }
    out.append(points[points.count - 1])
    return out
}

// MARK: - LineStyle Extensions

extension LineStyle {
    public var dashPattern: [CGFloat]? {
        switch self {
        case .solid, .thick: return nil
        case .dotted: return [2, 4]
        case .dashed: return [8, 4]
        }
    }

    public var widthMultiplier: CGFloat {
        self == .thick ? 2.0 : 1.0
    }
}
