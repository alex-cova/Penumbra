import Foundation

// Geometry contract applied after the layered engine (and by the architecture
// router). Structural frames land on a 4px grid, ports that share a side fan
// apart, orthogonal routes stay out of boxes that are not an endpoint or an
// ancestor, parallel runs keep a gap, and edge labels sit off the stroke.
// Text baselines, stroke centers, and arrow tips are not snapped.

struct GeoFrame: Equatable {
    var left: Double
    var top: Double
    var width: Double
    var height: Double

    var right: Double { left + width }
    var bottom: Double { top + height }
}

struct GeoPoint: Equatable {
    var x: Double
    var y: Double
}

private enum GeoSide {
    case top, right, bottom, left
}

func geoCeil4(_ value: Double) -> Double {
    let scaled = value / 4
    let nearest = scaled.rounded()
    if abs(scaled - nearest) < 1e-6 { return nearest * 4 }
    return scaled.rounded(.up) * 4
}

func geoFloor4(_ value: Double) -> Double {
    let scaled = value / 4
    let nearest = scaled.rounded()
    if abs(scaled - nearest) < 1e-6 { return nearest * 4 }
    return scaled.rounded(.down) * 4
}

/// Ceils every frame onto the 4px grid, then grows each group so it still
/// contains its children. Origins move up (and left, when a child would
/// otherwise stick out); sizes never shrink.
func snapStructuralFrames(_ frames: inout [GeoFrame], parentOf: [Int]) {
    for i in frames.indices {
        frames[i].left = geoCeil4(frames[i].left)
        frames[i].top = geoCeil4(frames[i].top)
        if frames[i].width > 0.5 { frames[i].width = max(4, geoCeil4(frames[i].width)) }
        if frames[i].height > 0.5 { frames[i].height = max(4, geoCeil4(frames[i].height)) }
    }
    var children = [[Int]](repeating: [], count: frames.count)
    for i in frames.indices {
        let parent = i < parentOf.count ? parentOf[i] : -1
        if parent >= 0 && parent < frames.count && parent != i {
            children[parent].append(i)
        }
    }
    func depth(_ index: Int) -> Int {
        var d = 0
        var parent = index < parentOf.count ? parentOf[index] : -1
        var seen = Set<Int>()
        while parent >= 0 && parent < frames.count && seen.insert(parent).inserted {
            d += 1
            parent = parent < parentOf.count ? parentOf[parent] : -1
        }
        return d
    }
    for group in frames.indices.sorted(by: { depth($0) > depth($1) }) where !children[group].isEmpty {
        var left = frames[group].left
        var top = frames[group].top
        var right = frames[group].right
        var bottom = frames[group].bottom
        for child in children[group] {
            left = min(left, frames[child].left)
            top = min(top, frames[child].top)
            right = max(right, frames[child].right)
            bottom = max(bottom, frames[child].bottom)
        }
        left = geoFloor4(left)
        top = geoFloor4(top)
        right = geoCeil4(right)
        bottom = geoCeil4(bottom)
        frames[group].left = left
        frames[group].top = top
        frames[group].width = max(4, right - left)
        frames[group].height = max(4, bottom - top)
    }
}

/// Port `k` (1...count) sits at `length * k / (count + 1)` when that keeps
/// 12px between ports and 8px off each corner. Otherwise the ports spread
/// across the inset span.
func fanPortOffsets(length: Double, count: Int) -> [Double] {
    if count <= 1 { return [max(0, length) / 2] }
    let corner = 8.0
    let minGap = 12.0
    if length <= corner * 2 {
        let start = length * 0.25
        let end = length * 0.75
        let step = (end - start) / Double(count - 1)
        return (0..<count).map { start + step * Double($0) }
    }
    let ideal = (1...count).map { length * Double($0) / Double(count + 1) }
    let gapsFit = zip(ideal, ideal.dropFirst()).allSatisfy { $1 - $0 >= minGap - 0.01 }
    let insetsFit = ideal.allSatisfy { $0 >= corner - 0.01 && $0 <= length - corner + 0.01 }
    if gapsFit && insetsFit { return ideal }
    let usable = length - 2 * corner
    let step = usable / Double(count - 1)
    return (0..<count).map { corner + Double($0) * step }
}

/// A segment crosses the open interior of `frame`. Touching the border,
/// which is where a port sits, does not count.
func segmentHitsRectInterior(_ a: GeoPoint, _ b: GeoPoint, _ frame: GeoFrame) -> Bool {
    let eps = 0.75
    let left = frame.left + eps
    let right = frame.right - eps
    let top = frame.top + eps
    let bottom = frame.bottom - eps
    if right <= left || bottom <= top { return false }
    let x1 = min(a.x, b.x)
    let x2 = max(a.x, b.x)
    let y1 = min(a.y, b.y)
    let y2 = max(a.y, b.y)
    if abs(a.y - b.y) <= 0.5 {
        return a.y > top && a.y < bottom && min(x2, right) - max(x1, left) > eps
    }
    if abs(a.x - b.x) <= 0.5 {
        return a.x > left && a.x < right && min(y2, bottom) - max(y1, top) > eps
    }
    return min(x2, right) - max(x1, left) > eps && min(y2, bottom) - max(y1, top) > eps
}

/// Snaps compound frames, fans shared ports, pulls routes out of third boxes,
/// separates parallel runs, and shifts labels off the stroke. Returns the
/// bounding size of the snapped diagram, including routes and labels.
func applyGeometryContract(nodes: inout [CompoundNode], edges: inout [CompoundEdge]) -> (width: Double, height: Double) {
    guard !nodes.isEmpty else { return (0, 0) }
    var frames: [GeoFrame] = nodes.map { node in
        GeoFrame(left: node.x - node.w / 2, top: node.y - node.h / 2, width: node.w, height: node.h)
    }
    let parentOf = nodes.map(\.parent)
    snapStructuralFrames(&frames, parentOf: parentOf)
    for i in nodes.indices {
        nodes[i].w = frames[i].width
        nodes[i].h = frames[i].height
        nodes[i].x = frames[i].left + frames[i].width / 2
        nodes[i].y = frames[i].top + frames[i].height / 2
    }

    var polylines: [[GeoPoint]] = edges.map { decodeRoute($0.route) }
    var endpointSide: [(start: GeoSide, end: GeoSide)] = []
    for (index, edge) in edges.enumerated() {
        let pts = polylines[index]
        guard pts.count >= 2,
              edge.src >= 0, edge.src < frames.count,
              edge.dst >= 0, edge.dst < frames.count
        else {
            endpointSide.append((.right, .left))
            continue
        }
        let start = side(of: pts[0], on: frames[edge.src], toward: pts[1])
        let end = side(of: pts[pts.count - 1], on: frames[edge.dst], toward: pts[pts.count - 2])
        endpointSide.append((start, end))
        polylines[index][0] = pin(pts[0], to: start, on: frames[edge.src])
        polylines[index][polylines[index].count - 1] = pin(pts[pts.count - 1], to: end, on: frames[edge.dst])
    }
    fanEndpoints(&polylines, edges: edges, frames: frames, sides: endpointSide)
    for index in polylines.indices where polylines[index].count >= 2 {
        polylines[index] = orthogonalize(polylines[index])
    }

    let allowed = edges.map { allowedFrames(src: $0.src, dst: $0.dst, parentOf: parentOf, count: frames.count) }
    for index in polylines.indices {
        let obstacles = frames.enumerated().compactMap { i, frame -> GeoFrame? in
            allowed[index].contains(i) ? nil : frame
        }
        polylines[index] = detourAround(polylines[index], obstacles: obstacles)
    }
    separateParallel(&polylines, gap: 12)
    for index in polylines.indices {
        let obstacles = frames.enumerated().compactMap { i, frame -> GeoFrame? in
            allowed[index].contains(i) ? nil : frame
        }
        polylines[index] = detourAround(polylines[index], obstacles: obstacles)
    }

    for index in edges.indices {
        edges[index].route = encodeRoute(polylines[index])
        offsetLabel(&edges[index], points: polylines[index], frames: frames, allowed: allowed[index])
    }

    var maxX = 0.0
    var maxY = 0.0
    for frame in frames {
        maxX = max(maxX, frame.right)
        maxY = max(maxY, frame.bottom)
    }
    for edge in edges {
        var k = 0
        while k + 1 < edge.route.count {
            maxX = max(maxX, edge.route[k])
            maxY = max(maxY, edge.route[k + 1])
            k += 3
        }
        if edge.labelW > 0 || edge.labelH > 0 {
            maxX = max(maxX, edge.labelX + edge.labelW / 2)
            maxY = max(maxY, edge.labelY + edge.labelH / 2)
        }
    }
    return (maxX, maxY)
}

/// Inserts an 8px semicircle on the later route where two orthogonal runs cross.
func insertCrossingHops(_ routes: inout [[GeoPoint]], radius: Double = 8) {
    struct Crossing {
        var route: Int
        var segment: Int
        var point: GeoPoint
        var horizontal: Bool
    }
    var hits: [Crossing] = []
    for i in routes.indices {
        for j in (i + 1)..<routes.count {
            let aSegs = routes[i].count - 1
            let bSegs = routes[j].count - 1
            if aSegs < 1 || bSegs < 1 { continue }
            for ai in 0..<aSegs {
                for bi in 0..<bSegs {
                    if let hit = orthogonalCrossing(routes[i][ai], routes[i][ai + 1], routes[j][bi], routes[j][bi + 1]) {
                        let laterHorizontal = abs(routes[j][bi].y - routes[j][bi + 1].y) <= 0.5
                        hits.append(Crossing(route: j, segment: bi, point: hit, horizontal: laterHorizontal))
                    }
                }
            }
        }
    }
    var byRoute = [Int: [Crossing]]()
    for hit in hits { byRoute[hit.route, default: []].append(hit) }
    for (route, crossings) in byRoute {
        let ordered = crossings.sorted { lhs, rhs in
            if lhs.segment != rhs.segment { return lhs.segment > rhs.segment }
            let lhsAt = lhs.horizontal ? lhs.point.x : lhs.point.y
            let rhsAt = rhs.horizontal ? rhs.point.x : rhs.point.y
            return lhsAt > rhsAt
        }
        for hit in ordered {
            routes[route] = spliceHop(routes[route], segment: hit.segment, at: hit.point, horizontal: hit.horizontal, radius: radius)
        }
    }
}

// MARK: - Routes

private func decodeRoute(_ route: [Double]) -> [GeoPoint] {
    var points: [GeoPoint] = []
    var k = 0
    while k + 1 < route.count {
        points.append(GeoPoint(x: route[k], y: route[k + 1]))
        k += 3
    }
    return points
}

private func encodeRoute(_ points: [GeoPoint]) -> [Double] {
    var route: [Double] = []
    for (index, point) in points.enumerated() {
        let other: GeoPoint
        if index == 0 {
            other = points.count > 1 ? points[1] : point
        } else {
            other = points[index - 1]
        }
        let horizontal = abs(point.x - other.x) >= abs(point.y - other.y)
        route.append(point.x)
        route.append(point.y)
        route.append(horizontal ? 1 : 0)
    }
    return route
}

private func side(of point: GeoPoint, on frame: GeoFrame, toward next: GeoPoint) -> GeoSide {
    let eps = 2.0
    if abs(point.y - frame.top) <= eps && point.x >= frame.left - eps && point.x <= frame.right + eps { return .top }
    if abs(point.y - frame.bottom) <= eps && point.x >= frame.left - eps && point.x <= frame.right + eps { return .bottom }
    if abs(point.x - frame.left) <= eps && point.y >= frame.top - eps && point.y <= frame.bottom + eps { return .left }
    if abs(point.x - frame.right) <= eps && point.y >= frame.top - eps && point.y <= frame.bottom + eps { return .right }
    if abs(next.x - point.x) >= abs(next.y - point.y) {
        return next.x >= point.x ? .right : .left
    }
    return next.y >= point.y ? .bottom : .top
}

private func pin(_ point: GeoPoint, to side: GeoSide, on frame: GeoFrame) -> GeoPoint {
    switch side {
    case .top, .bottom:
        let y = side == .top ? frame.top : frame.bottom
        return GeoPoint(x: clampAlong(point.x, origin: frame.left, length: frame.width), y: y)
    case .left, .right:
        let x = side == .left ? frame.left : frame.right
        return GeoPoint(x: x, y: clampAlong(point.y, origin: frame.top, length: frame.height))
    }
}

private func clampAlong(_ value: Double, origin: Double, length: Double) -> Double {
    let corner = length > 16 ? 8.0 : 0
    let local = min(max(value - origin, corner), max(corner, length - corner))
    return origin + local
}

private struct PortRef {
    var edge: Int
    var isStart: Bool
    var along: Double
}

private func fanEndpoints(_ polylines: inout [[GeoPoint]], edges: [CompoundEdge], frames: [GeoFrame], sides: [(start: GeoSide, end: GeoSide)]) {
    struct Key: Hashable {
        var node: Int
        var side: Int
    }
    func sideIndex(_ side: GeoSide) -> Int {
        switch side {
        case .top: return 0
        case .right: return 1
        case .bottom: return 2
        case .left: return 3
        }
    }
    var groups: [Key: [PortRef]] = [:]
    for (index, edge) in edges.enumerated() {
        guard polylines[index].count >= 2 else { continue }
        let start = polylines[index][0]
        let end = polylines[index][polylines[index].count - 1]
        let startSide = sides[index].start
        let endSide = sides[index].end
        if edge.src >= 0 && edge.src < frames.count {
            let along = (startSide == .top || startSide == .bottom) ? start.x : start.y
            groups[Key(node: edge.src, side: sideIndex(startSide)), default: []].append(
                PortRef(edge: index, isStart: true, along: along))
        }
        if edge.dst >= 0 && edge.dst < frames.count {
            let along = (endSide == .top || endSide == .bottom) ? end.x : end.y
            groups[Key(node: edge.dst, side: sideIndex(endSide)), default: []].append(
                PortRef(edge: index, isStart: false, along: along))
        }
    }
    for (key, refs) in groups where refs.count >= 2 {
        let frame = frames[key.node]
        let geoSide = [GeoSide.top, .right, .bottom, .left][key.side]
        let length = (geoSide == .top || geoSide == .bottom) ? frame.width : frame.height
        let origin = (geoSide == .top || geoSide == .bottom) ? frame.left : frame.top
        let ordered = refs.enumerated().sorted { lhs, rhs in
            if abs(lhs.element.along - rhs.element.along) > 0.01 { return lhs.element.along < rhs.element.along }
            return lhs.offset < rhs.offset
        }
        let offsets = fanPortOffsets(length: length, count: ordered.count)
        for (slot, item) in ordered.enumerated() {
            let ref = item.element
            let along = origin + offsets[slot]
            var point = polylines[ref.edge][ref.isStart ? 0 : polylines[ref.edge].count - 1]
            if geoSide == .top || geoSide == .bottom {
                point.x = along
            } else {
                point.y = along
            }
            let idx = ref.isStart ? 0 : polylines[ref.edge].count - 1
            let old = polylines[ref.edge][idx]
            polylines[ref.edge][idx] = point
            propagate(alongDelta: geoSide == .top || geoSide == .bottom ? point.x - old.x : point.y - old.y,
                      horizontalSide: geoSide == .top || geoSide == .bottom,
                      from: idx, in: &polylines[ref.edge], old: old)
        }
    }
}

private func propagate(alongDelta: Double, horizontalSide: Bool, from index: Int, in points: inout [GeoPoint], old: GeoPoint) {
    if abs(alongDelta) < 0.01 { return }
    let step = index == 0 ? 1 : -1
    var cursor = index + step
    while cursor >= 0 && cursor < points.count {
        if cursor == 0 || cursor == points.count - 1 { break }
        if horizontalSide {
            if abs(points[cursor].x - old.x) > 0.75 { break }
            points[cursor].x += alongDelta
        } else {
            if abs(points[cursor].y - old.y) > 0.75 { break }
            points[cursor].y += alongDelta
        }
        cursor += step
    }
}

private func orthogonalize(_ points: [GeoPoint]) -> [GeoPoint] {
    guard points.count >= 2 else { return points }
    var out: [GeoPoint] = [points[0]]
    for point in points.dropFirst() {
        let prev = out[out.count - 1]
        if abs(prev.x - point.x) <= 0.5 || abs(prev.y - point.y) <= 0.5 {
            if hypot(point.x - prev.x, point.y - prev.y) > 0.01 { out.append(point) }
            continue
        }
        let midX = (prev.x + point.x) / 2
        out.append(GeoPoint(x: midX, y: prev.y))
        out.append(GeoPoint(x: midX, y: point.y))
        out.append(point)
    }
    return out
}

private func allowedFrames(src: Int, dst: Int, parentOf: [Int], count: Int) -> Set<Int> {
    var allowed = Set<Int>()
    func climb(_ start: Int) {
        var node = start
        var seen = Set<Int>()
        while node >= 0 && node < count && seen.insert(node).inserted {
            allowed.insert(node)
            node = node < parentOf.count ? parentOf[node] : -1
        }
    }
    climb(src)
    climb(dst)
    return allowed
}

private func detourAround(_ points: [GeoPoint], obstacles: [GeoFrame]) -> [GeoPoint] {
    var pts = points
    guard pts.count >= 2, !obstacles.isEmpty else { return pts }
    for _ in 0..<8 {
        var hitIndex: Int?
        var hits: [GeoFrame] = []
        for index in 0..<(pts.count - 1) {
            let found = obstacles.filter { segmentHitsRectInterior(pts[index], pts[index + 1], $0) }
            if !found.isEmpty {
                hitIndex = index
                hits = found
                break
            }
        }
        guard let index = hitIndex else { break }
        let a = pts[index]
        let b = pts[index + 1]
        let horizontal = abs(a.y - b.y) <= abs(a.x - b.x)
        var replacement: [GeoPoint]
        if horizontal {
            let top = hits.map(\.top).min() ?? a.y
            let bottom = hits.map(\.bottom).max() ?? a.y
            let lane = (a.y - top) <= (bottom - a.y) ? top - 12 : bottom + 12
            let dir = b.x >= a.x ? 1.0 : -1.0
            replacement = [
                a,
                GeoPoint(x: a.x + dir * 12, y: a.y),
                GeoPoint(x: a.x + dir * 12, y: lane),
                GeoPoint(x: b.x - dir * 12, y: lane),
                GeoPoint(x: b.x - dir * 12, y: b.y),
                b,
            ]
        } else {
            let left = hits.map(\.left).min() ?? a.x
            let right = hits.map(\.right).max() ?? a.x
            let lane = (a.x - left) <= (right - a.x) ? left - 12 : right + 12
            let dir = b.y >= a.y ? 1.0 : -1.0
            replacement = [
                a,
                GeoPoint(x: a.x, y: a.y + dir * 12),
                GeoPoint(x: lane, y: a.y + dir * 12),
                GeoPoint(x: lane, y: b.y - dir * 12),
                GeoPoint(x: b.x, y: b.y - dir * 12),
                b,
            ]
        }
        pts.replaceSubrange(index...(index + 1), with: replacement)
        pts = orthogonalize(pts)
    }
    return pts
}

func separateParallel(_ routes: inout [[GeoPoint]], gap: Double) {
    struct Run {
        var route: Int
        var lo: Int
        var hi: Int
        var horizontal: Bool
        var fixed: Double
        var span0: Double
        var span1: Double
    }
    func collect() -> [Run] {
        var runs: [Run] = []
        for (route, points) in routes.enumerated() where points.count >= 2 {
            var index = 0
            while index < points.count - 1 {
                let horizontal = abs(points[index].y - points[index + 1].y) <= 0.5
                let vertical = abs(points[index].x - points[index + 1].x) <= 0.5
                if !horizontal && !vertical { index += 1; continue }
                var end = index + 1
                while end < points.count - 1 {
                    let same = horizontal
                        ? abs(points[end].y - points[end + 1].y) <= 0.5
                        : abs(points[end].x - points[end + 1].x) <= 0.5
                    if !same { break }
                    end += 1
                }
                let interior = index > 0 && end < points.count - 1
                if interior {
                    if horizontal {
                        let xs = points[index...end].map(\.x)
                        runs.append(Run(route: route, lo: index, hi: end, horizontal: true,
                                        fixed: points[index].y, span0: xs.min() ?? 0, span1: xs.max() ?? 0))
                    } else {
                        let ys = points[index...end].map(\.y)
                        runs.append(Run(route: route, lo: index, hi: end, horizontal: false,
                                        fixed: points[index].x, span0: ys.min() ?? 0, span1: ys.max() ?? 0))
                    }
                }
                index = end
            }
        }
        return runs
    }
    for _ in 0..<4 {
        let runs = collect()
        var moved = false
        for i in runs.indices {
            for j in (i + 1)..<runs.count {
                let a = runs[i]
                let b = runs[j]
                if a.route == b.route || a.horizontal != b.horizontal { continue }
                if abs(a.fixed - b.fixed) < 0.5 || abs(a.fixed - b.fixed) >= gap { continue }
                let overlap = min(a.span1, b.span1) - max(a.span0, b.span0)
                if overlap <= 1 { continue }
                let push = a.fixed >= b.fixed ? a : b
                let other = push.route == a.route && push.lo == a.lo ? b : a
                let dir = push.fixed >= other.fixed ? 1.0 : -1.0
                let delta = other.fixed + dir * gap - push.fixed
                if abs(delta) < 0.01 { continue }
                for k in push.lo...push.hi {
                    if push.horizontal {
                        routes[push.route][k].y += delta
                    } else {
                        routes[push.route][k].x += delta
                    }
                }
                moved = true
                break
            }
            if moved { break }
        }
        if !moved { break }
    }
}

private func offsetLabel(_ edge: inout CompoundEdge, points: [GeoPoint], frames: [GeoFrame], allowed: Set<Int>) {
    guard edge.labelW > 0.5 || edge.labelH > 0.5, points.count >= 2 else { return }
    let origin = GeoPoint(x: edge.labelX, y: edge.labelY)
    var best = 0
    var bestDistance = Double.greatestFiniteMagnitude
    for index in 0..<(points.count - 1) {
        let distance = distanceToSegment(origin, points[index], points[index + 1])
        if distance < bestDistance {
            bestDistance = distance
            best = index
        }
    }
    let a = points[best]
    let b = points[best + 1]
    let mid = GeoPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    let horizontal = abs(a.y - b.y) <= abs(a.x - b.x)
    let half = horizontal ? edge.labelH / 2 : edge.labelW / 2
    let shift = half + 8
    let candidates = horizontal
        ? [GeoPoint(x: mid.x, y: mid.y - shift), GeoPoint(x: mid.x, y: mid.y + shift)]
        : [GeoPoint(x: mid.x + shift, y: mid.y), GeoPoint(x: mid.x - shift, y: mid.y)]
    func overlapsNode(_ point: GeoPoint) -> Bool {
        let label = GeoFrame(left: point.x - edge.labelW / 2, top: point.y - edge.labelH / 2,
                             width: max(edge.labelW, 1), height: max(edge.labelH, 1))
        for (index, frame) in frames.enumerated() where !allowed.contains(index) {
            if label.right > frame.left && label.left < frame.right && label.bottom > frame.top && label.top < frame.bottom {
                return true
            }
        }
        return false
    }
    let chosen = candidates.first { !overlapsNode($0) } ?? candidates[0]
    edge.labelX = chosen.x
    edge.labelY = chosen.y
}

private func distanceToSegment(_ point: GeoPoint, _ a: GeoPoint, _ b: GeoPoint) -> Double {
    let dx = b.x - a.x
    let dy = b.y - a.y
    let len2 = dx * dx + dy * dy
    if len2 < 1e-6 { return hypot(point.x - a.x, point.y - a.y) }
    let t = min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / len2))
    return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
}

private func orthogonalCrossing(_ a: GeoPoint, _ b: GeoPoint, _ c: GeoPoint, _ d: GeoPoint) -> GeoPoint? {
    let abH = abs(a.y - b.y) <= 0.5
    let abV = abs(a.x - b.x) <= 0.5
    let cdH = abs(c.y - d.y) <= 0.5
    let cdV = abs(c.x - d.x) <= 0.5
    guard (abH && cdV) || (abV && cdH) else { return nil }
    let h1 = abH ? a : c
    let h2 = abH ? b : d
    let v1 = abV ? a : c
    let v2 = abV ? b : d
    let y = h1.y
    let x = v1.x
    let onH = x > min(h1.x, h2.x) + 1 && x < max(h1.x, h2.x) - 1
    let onV = y > min(v1.y, v2.y) + 1 && y < max(v1.y, v2.y) - 1
    if onH && onV { return GeoPoint(x: x, y: y) }
    return nil
}

private func spliceHop(_ points: [GeoPoint], segment: Int, at hit: GeoPoint, horizontal: Bool, radius: Double) -> [GeoPoint] {
    guard segment + 1 < points.count else { return points }
    let a = points[segment]
    let b = points[segment + 1]
    let span = horizontal ? abs(b.x - a.x) : abs(b.y - a.y)
    if span < radius * 2 + 2 { return points }
    let steps = 4
    var arc: [GeoPoint] = []
    for step in 0...steps {
        let t = Double(step) / Double(steps) * Double.pi
        if horizontal {
            let dir = b.x >= a.x ? 1.0 : -1.0
            let x = hit.x - dir * radius + dir * (radius * 2) * Double(step) / Double(steps)
            arc.append(GeoPoint(x: x, y: hit.y - sin(t) * radius))
        } else {
            let dir = b.y >= a.y ? 1.0 : -1.0
            let y = hit.y - dir * radius + dir * (radius * 2) * Double(step) / Double(steps)
            arc.append(GeoPoint(x: hit.x + sin(t) * radius, y: y))
        }
    }
    var out = Array(points.prefix(segment + 1))
    if hypot(out[out.count - 1].x - arc[0].x, out[out.count - 1].y - arc[0].y) > 0.5 {
        out.append(arc[0])
    }
    out.append(contentsOf: arc.dropFirst())
    let tail = points[(segment + 1)...]
    if let first = tail.first, hypot(out[out.count - 1].x - first.x, out[out.count - 1].y - first.y) <= 0.5 {
        out.append(contentsOf: tail.dropFirst())
    } else {
        out.append(contentsOf: tail)
    }
    return out
}
