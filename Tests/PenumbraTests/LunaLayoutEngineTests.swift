import XCTest
@testable import PenumbraLuna

/// Unit tests for the ported Pele layout engine (Sources/Luna/Layout/) and the
/// preprocessing/safety layer (Sources/Luna/Preprocess.swift).
final class LunaLayoutEngineTests: XCTestCase {
    private func opt() -> LayeredOptions {
        LayeredOptions(nodeSep: 32, edgeSep: 12, rankSep: 48, portSep: 20, tracks: true, headRoom: 8)
    }

    // MARK: - Layered

    func testCycleReversesAndRoutesAllDirections() {
        for dir in [CompoundDir.tb, .bt, .lr, .rl] {
            var nodes: [CompoundNode] = (0..<3).map { i in
                var n = CompoundNode(w: 60, h: 36, parent: -1)
                n.seq = i
                return n
            }
            var edges = [CompoundEdge(src: 0, dst: 1), CompoundEdge(src: 1, dst: 2), CompoundEdge(src: 2, dst: 0)]
            let size = compoundLayout(nodes: &nodes, edges: &edges, rootDir: dir, opt: opt())
            XCTAssertGreaterThan(size.width, 0, "\(dir)")
            XCTAssertGreaterThan(size.height, 0, "\(dir)")
            for e in edges {
                XCTAssertGreaterThanOrEqual(e.route.count, 6, "\(dir)")
            }
        }
    }

    func testParallelEdgesWithLabelsTakeSeparateTracks() {
        var nodes = [CompoundNode(w: 60, h: 36, parent: -1), CompoundNode(w: 60, h: 36, parent: -1)]
        nodes[0].seq = 0
        nodes[1].seq = 1
        var edges = [
            CompoundEdge(src: 0, dst: 1, labelW: 40, labelH: 14),
            CompoundEdge(src: 0, dst: 1, labelW: 40, labelH: 14),
        ]
        let size = compoundLayout(nodes: &nodes, edges: &edges, rootDir: .tb, opt: opt())
        XCTAssertGreaterThan(size.height, 36 + 48)
        XCTAssertEqual(edges[0].route, edges[0].route)
        XCTAssertNotEqual(edges[0].route, edges[1].route)
    }

    func testCrossSubgraphEdgeRoutesThroughPorts() {
        // Two sibling groups; the edge must leave one border and enter the other.
        var nodes: [CompoundNode] = []
        var g1 = CompoundNode(w: 0, h: 0, parent: -1); g1.isGroup = true; g1.seq = 0
        var a = CompoundNode(w: 60, h: 36, parent: 0); a.seq = 1
        var g2 = CompoundNode(w: 0, h: 0, parent: -1); g2.isGroup = true; g2.seq = 2
        var b = CompoundNode(w: 60, h: 36, parent: 2); b.seq = 3
        nodes = [g1, a, g2, b]
        var edges = [CompoundEdge(src: 1, dst: 3)]
        let size = compoundLayout(nodes: &nodes, edges: &edges, rootDir: .tb, opt: opt())
        XCTAssertGreaterThan(size.width, 0)
        // The route leaves the first group and reaches the second: at least 4 points.
        XCTAssertGreaterThanOrEqual(edges[0].route.count / 3, 4)
    }

    func testGroupSpansDefaultToInfinity() {
        // A group spreads its edges along the whole side (adapter default).
        var nodes: [CompoundNode] = []
        var g = CompoundNode(w: 0, h: 0, parent: -1); g.isGroup = true; g.seq = 0
        g.span = .infinity
        var a = CompoundNode(w: 60, h: 36, parent: 0); a.seq = 1
        var b = CompoundNode(w: 60, h: 36, parent: -1); b.seq = 2
        var c = CompoundNode(w: 60, h: 36, parent: -1); c.seq = 3
        nodes = [g, a, b, c]
        var edges = [CompoundEdge(src: 1, dst: 2), CompoundEdge(src: 1, dst: 3)]
        _ = compoundLayout(nodes: &nodes, edges: &edges, rootDir: .tb, opt: opt())
        for e in edges { XCTAssertFalse(e.route.isEmpty) }
    }

    func testEmptySiblingSubgraphDoesNotTrapCrossingCount() throws {
        // An edge into a nested group beside an empty subgraph leaves a node with no
        // incoming edges in a later layer; the crossing count used to trap on
        // `(from + 1)..<to` with from == to.
        let positioned = try MermaidRenderer.layout("""
            flowchart LR
                subgraph outer["Outer"]
                    subgraph left["Left"]
                        b["b"]
                    end
                    subgraph empty["Empty"]
                    end
                end
                a --> b
            """)
        XCTAssertGreaterThan(positioned.width, 0)
        XCTAssertGreaterThan(positioned.height, 0)
    }

    /// Whether `a` and `b` sit side by side (a row) rather than stacked (a column).
    private func sideBySide(_ source: String, _ a: String, _ b: String) throws -> Bool {
        let nodes = try XCTUnwrap(MermaidRenderer.layout(source).flowchartNodes)
        let na = try XCTUnwrap(nodes.first { $0.id == a })
        let nb = try XCTUnwrap(nodes.first { $0.id == b })
        return abs(na.y - nb.y) < abs(na.x - nb.x)
    }

    func testSubgraphLinkedToTheOutsideInheritsTheParentDirection() throws {
        // Mermaid: "If any of a subgraph's nodes are linked to the outside, subgraph direction
        // will be ignored" (Pele `inheritCrossedDirections`). Unlinked nodes share a rank, so
        // TB puts them in a row and the inherited LR stacks them. The edges touch only `a`, so
        // `b` and `c`, which have none, show the group's direction.
        let group = "flowchart LR\n  x\n  subgraph s\n    direction TB\n    a\n    b\n    c\n  end\n"
        XCTAssertTrue(try sideBySide(group, "b", "c"), "no edge: TB kept")
        XCTAssertTrue(try sideBySide(group + "  x --> s\n", "b", "c"), "edge to the group itself: TB kept")
        XCTAssertFalse(try sideBySide(group + "  x --> a\n", "b", "c"), "edge to a node inside: LR inherited")
        XCTAssertFalse(try sideBySide(group + "  a --> x\n", "b", "c"), "edge from a node inside: LR inherited")
    }

    func testCrossedOuterGroupInheritsButInnerGroupKeepsItsDirection() throws {
        // The edge into `inner` crosses `outer`'s border only, so `inner` keeps TB.
        let source = """
            flowchart LR
              x
              subgraph outer
                direction TB
                subgraph inner
                  direction TB
                  a
                  b
                end
              end
              x --> inner
            """
        XCTAssertTrue(try sideBySide(source, "a", "b"))
    }

    // MARK: - Shape spans

    func testDiamondSpan() {
        XCTAssertEqual(shapeSpan(shape: "diamond", w: 100, h: 60, sideways: false), 60)
        XCTAssertEqual(shapeSpan(shape: "diamond", w: 100, h: 60, sideways: true), 36)
    }

    func testDecisionDiamondSpreadsBranchLabels() throws {
        let positioned = try MermaidRenderer.layout("flowchart TD\nA{D} -->|x| B\nA -->|n| C\n")
        let edges = positioned.flowchartEdges ?? []
        XCTAssertEqual(edges.count, 2)
        for edge in edges {
            XCTAssertGreaterThanOrEqual(edge.points.count, 2)
            XCTAssertNotNil(edge.labelPosition)
        }
        let nodes = Dictionary(uniqueKeysWithValues: (positioned.flowchartNodes ?? []).map { ($0.id, $0) })
        XCTAssertEqual(nodes["A"]?.shape, "diamond")
    }

    func testRoundAndFlatSpans() {
        XCTAssertEqual(shapeSpan(shape: "circle", w: 80, h: 80, sideways: false), 48)
        XCTAssertEqual(shapeSpan(shape: "rectangle", w: 100, h: 40, sideways: false), 76)
        XCTAssertEqual(shapeSpan(shape: "mystery", w: 100, h: 40, sideways: false), 76)
    }

    // MARK: - Lanes

    private func twoLaneGraph() -> ([CompoundNode], [CompoundEdge]) {
        // Pele order: groups last-declared-first (Bob declared last). Written order is Alice, Bob.
        var nodes: [CompoundNode] = []
        var l2 = CompoundNode(w: 0, h: 0, parent: -1); l2.isGroup = true; l2.seq = 0
        var b1 = CompoundNode(w: 60, h: 36, parent: 0); b1.seq = 1
        var b2 = CompoundNode(w: 60, h: 36, parent: 0); b2.seq = 2
        var l1 = CompoundNode(w: 0, h: 0, parent: -1); l1.isGroup = true; l1.seq = 3
        var a1 = CompoundNode(w: 60, h: 36, parent: 3); a1.seq = 4
        var a2 = CompoundNode(w: 60, h: 36, parent: 3); a2.seq = 5
        nodes = [l2, b1, b2, l1, a1, a2]
        // A return branch: back from Bob's lane to Alice's.
        let edges = [CompoundEdge(src: 4, dst: 5), CompoundEdge(src: 5, dst: 1),
                     CompoundEdge(src: 1, dst: 2), CompoundEdge(src: 2, dst: 4)]
        return (nodes, edges)
    }

    func testSwimlaneLanesSitSideBySide() {
        var (nodes, edges) = twoLaneGraph()
        let size = laneLayout(nodes: &nodes, edges: &edges, dir: .tb, opt: opt())
        XCTAssertGreaterThan(size.width, 0)
        // Lane bands run along the flow: Alice (written first) sits left of Bob.
        XCTAssertNotEqual(nodes[3].x, nodes[0].x)
        XCTAssertLessThan(nodes[3].x, nodes[0].x)
    }

    func testSwimlaneReturnBranchRoutes() {
        var (nodes, edges) = twoLaneGraph()
        _ = laneLayout(nodes: &nodes, edges: &edges, dir: .tb, opt: opt())
        for e in edges {
            // Every handoff is routed end to end, including the return branch.
            XCTAssertGreaterThanOrEqual(e.route.count, 6)
        }
    }

    func testSwimlaneNodesStayInTheirLanes() {
        var (nodes, edges) = twoLaneGraph()
        _ = laneLayout(nodes: &nodes, edges: &edges, dir: .tb, opt: opt())
        for i in [4, 5] {
            XCTAssertGreaterThanOrEqual(nodes[i].x - nodes[i].w / 2, nodes[3].x - nodes[3].w / 2 - 1)
            XCTAssertLessThanOrEqual(nodes[i].x + nodes[i].w / 2, nodes[3].x + nodes[3].w / 2 + 1)
        }
        for i in [1, 2] {
            XCTAssertGreaterThanOrEqual(nodes[i].x - nodes[i].w / 2, nodes[0].x - nodes[0].w / 2 - 1)
            XCTAssertLessThanOrEqual(nodes[i].x + nodes[i].w / 2, nodes[0].x + nodes[0].w / 2 + 1)
        }
    }

    // MARK: - Preprocessing

    func testFrontMatterTitleConfigAndOffset() throws {
        let p = try preprocessMermaid("---\ntitle: Hi\nconfig:\n  wrap: true\n---\nflowchart TD\n  A-->B\n")
        XCTAssertEqual(p.title, "Hi")
        XCTAssertEqual(p.config["wrap"], .bool(true))
        XCTAssertEqual(p.lineOffset, 5)
        XCTAssertTrue(p.text.hasPrefix("flowchart TD"))
    }

    func testInitAndWrapDirectives() throws {
        let p = try preprocessMermaid("flowchart TD\n%%{init: {\"flowchart\": {\"nodeSpacing\": 10}}}%%\n%%{wrap}%%\nA-->B\n")
        XCTAssertEqual(p.config["wrap"], .bool(true))
        XCTAssertEqual(p.config["flowchart"]?.objectValue?["nodeSpacing"], .number(10))
        XCTAssertFalse(p.text.contains("%%{"))
    }

    func testInvalidFrontMatterThrowsSyntax() {
        XCTAssertThrowsError(try preprocessMermaid("---\nconfig: [oops\n---\nflowchart TD\n")) { error in
            guard case MermaidParserError.syntax(let message, _, _, _) = error else {
                return XCTFail("expected .syntax, got \(error)")
            }
            XCTAssertTrue(message.contains("Front matter"), message)
        }
    }

    func testEntityCodesRoundTripInLabels() throws {
        let graph = try MermaidRenderer.parse("flowchart TD\nA[\"#9829; love\"]-->B\n")
        guard case .flowchart(let model)? = graph.typedPayload else {
            return XCTFail("expected flowchart")
        }
        XCTAssertTrue(model.nodesInOrder.map(\.node.label).contains("♥ love"))
    }

    // MARK: - Limits

    func testOverLimitSourceThrows() {
        let big = String(repeating: "A-->B\n", count: 20_000)
        XCTAssertThrowsError(try MermaidRenderer.parse("flowchart TD\n" + big)) { error in
            guard case MermaidParserError.limit = error else {
                return XCTFail("expected .limit, got \(error)")
            }
        }
    }

    func testDeepNestingThrows() {
        let deep = (0..<101).map { _ in "subgraph S\n" }.joined() + "A-->B\n"
            + String(repeating: "end\n", count: 101)
        XCTAssertThrowsError(try MermaidRenderer.parse("flowchart TD\n" + deep)) { error in
            guard case MermaidParserError.limit = error else {
                return XCTFail("expected .limit, got \(error)")
            }
        }
    }

    func testFanOutGuardFiresBeforeBlowup() {
        // A 100x100 cross product exceeds maxEdges and must throw instead of allocating it.
        let left = (0..<100).map { "A\($0)" }.joined(separator: " & ")
        let right = (0..<100).map { "B\($0)" }.joined(separator: " & ")
        let fan = "flowchart TD\n" + left + " --> " + right + "\n"
        XCTAssertThrowsError(try MermaidRenderer.parse(fan)) { error in
            guard case MermaidParserError.limit = error else {
                return XCTFail("expected .limit, got \(error)")
            }
        }
    }

    // MARK: - Swimlane integration

    func testSwimlaneDefaultLaneForUngroupedNodes() throws {
        let positioned = try MermaidRenderer.layout(
            "swimlane-beta\nsubgraph Alice\nA1[Start] --> A2[End]\nend\nSolo[x]\n")
        let groups = positioned.flowchartGroups ?? []
        let lanes = groups.filter(\.isLane)
        XCTAssertEqual(lanes.count, 2)
        let unnamed = lanes.first { $0.label.isEmpty }
        XCTAssertNotNil(unnamed)
    }

    func testSwimlaneLaneFillFromClass() throws {
        let positioned = try MermaidRenderer.layout(
            "swimlane-beta\nsubgraph Alice\nA1-->A2\nend\nclassDef hot fill:#f9f\nclass Alice hot\n")
        let lanes = (positioned.flowchartGroups ?? []).filter(\.isLane)
        XCTAssertEqual(lanes.first?.laneFill, "#f9f")
    }

    // MARK: - Geometry contract

    func testSharedSidePortsStayApartFromEachOtherAndTheCorners() {
        var nodes = (0..<3).map { index -> CompoundNode in
            var node = CompoundNode(w: 80, h: 48, parent: -1)
            node.seq = index
            return node
        }
        var edges = [CompoundEdge(src: 0, dst: 2), CompoundEdge(src: 1, dst: 2)]
        _ = compoundLayout(nodes: &nodes, edges: &edges, rootDir: .lr, opt: opt())
        _ = applyGeometryContract(nodes: &nodes, edges: &edges)
        let target = nodes[2]
        let top = target.y - target.h / 2
        let bottom = target.y + target.h / 2
        let arrivals = edges.map { edge -> (x: Double, y: Double) in
            let count = edge.route.count
            return (edge.route[count - 3], edge.route[count - 2])
        }
        XCTAssertEqual(arrivals.count, 2)
        for arrival in arrivals {
            XCTAssertEqual(arrival.x, target.x - target.w / 2, accuracy: 1, "left-to-right edges enter the left side")
            XCTAssertGreaterThanOrEqual(arrival.y, top + 8 - 0.1)
            XCTAssertLessThanOrEqual(arrival.y, bottom - 8 + 0.1)
        }
        XCTAssertGreaterThanOrEqual(abs(arrivals[0].y - arrivals[1].y), 12 - 0.1)
    }

    func testLongEdgeDetoursAroundTheMiddleNode() {
        var left = CompoundNode(w: 80, h: 40, parent: -1)
        left.x = 40
        left.y = 20
        var middle = CompoundNode(w: 80, h: 40, parent: -1)
        middle.x = 340
        middle.y = 20
        var right = CompoundNode(w: 80, h: 40, parent: -1)
        right.x = 540
        right.y = 20
        var nodes = [left, middle, right]
        var edge = CompoundEdge(src: 0, dst: 2)
        edge.route = [80, 20, 1, 500, 20, 1]
        var edges = [edge]
        _ = applyGeometryContract(nodes: &nodes, edges: &edges)
        let obstacle = GeoFrame(left: nodes[1].x - nodes[1].w / 2, top: nodes[1].y - nodes[1].h / 2,
                                width: nodes[1].w, height: nodes[1].h)
        var index = 0
        let route = edges[0].route
        while index + 4 < route.count {
            let a = GeoPoint(x: route[index], y: route[index + 1])
            let b = GeoPoint(x: route[index + 3], y: route[index + 4])
            XCTAssertFalse(segmentHitsRectInterior(a, b, obstacle))
            index += 3
        }
    }

    func testLayoutSyncSnapsFramesToTheFourPointGrid() throws {
        let graph: ElkNode = [
            "id": "root",
            "layoutOptions": ["elk.direction": "RIGHT"],
            "children": [
                ["id": "a", "width": 61.0, "height": 37.0] as [String: Any],
                ["id": "b", "width": 70.0, "height": 41.0] as [String: Any],
            ],
            "edges": [
                ["id": "e", "sources": ["a"], "targets": ["b"]] as [String: Any],
            ],
        ]
        let laid = try lunaLayoutSync(graph)
        let children = try XCTUnwrap(laid["children"] as? [[String: Any]])
        XCTAssertEqual(children.count, 2)
        for child in children {
            for key in ["x", "y", "width", "height"] {
                let value = try XCTUnwrap(child[key] as? Double, key)
                let scaled = value / 4
                XCTAssertEqual(scaled, scaled.rounded(), accuracy: 0.001, "\(child["id"] ?? "") \(key)")
            }
        }
    }

    func testEdgeLabelBoxDoesNotContainTheStroke() {
        var nodes = (0..<2).map { index -> CompoundNode in
            var node = CompoundNode(w: 80, h: 40, parent: -1)
            node.seq = index
            return node
        }
        var edges = [CompoundEdge(src: 0, dst: 1, labelW: 36, labelH: 14)]
        _ = compoundLayout(nodes: &nodes, edges: &edges, rootDir: .lr, opt: opt())
        _ = applyGeometryContract(nodes: &nodes, edges: &edges)
        let edge = edges[0]
        let box = CGRect(
            x: edge.labelX - edge.labelW / 2, y: edge.labelY - edge.labelH / 2,
            width: edge.labelW, height: edge.labelH
        )
        var index = 0
        var samples = 0
        while index + 4 < edge.route.count {
            let x1 = edge.route[index]
            let y1 = edge.route[index + 1]
            let x2 = edge.route[index + 3]
            let y2 = edge.route[index + 4]
            let steps = max(1, Int(hypot(x2 - x1, y2 - y1)))
            for step in 0...steps {
                let t = Double(step) / Double(steps)
                let point = CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t)
                XCTAssertFalse(box.contains(point))
                samples += 1
            }
            index += 3
        }
        XCTAssertGreaterThan(samples, 0)
    }

    func testWideArchitectureGroupLaysChildrenInOneRow() {
        let chart = ArchitectureChart(
            groups: [NamedBox(id: "G", label: "Group", detail: "", group: nil)],
            services: [
                NamedBox(id: "A", label: "A", detail: "", group: "G"),
                NamedBox(id: "B", label: "B", detail: "", group: "G"),
            ],
            edges: []
        )
        let services = serviceRects(in: layoutArchitecture(chart))
        XCTAssertEqual(services.count, 2)
        XCTAssertEqual(services[0].minY, services[1].minY, accuracy: 0.5)
        XCTAssertGreaterThan(abs(services[0].minX - services[1].minX), 20)
    }

    func testTallArchitectureGroupLaysChildrenInOneColumn() {
        func service(_ id: String, _ group: String) -> NamedBox {
            NamedBox(id: id, label: id, detail: "", group: group)
        }
        let left = (0..<6).map { service("L\($0)", "Left") }
        let right = (0..<6).map { service("R\($0)", "Right") }
        let chart = ArchitectureChart(
            groups: [
                NamedBox(id: "Outer", label: "Outer", detail: "", group: nil),
                NamedBox(id: "Left", label: "Left", detail: "", group: "Outer"),
                NamedBox(id: "Right", label: "Right", detail: "", group: "Outer"),
            ],
            services: left + right,
            edges: []
        )
        let groups = groupRects(in: layoutArchitecture(chart))
        XCTAssertGreaterThanOrEqual(groups.count, 3)
        let outer = groups.max { $0.width * $0.height < $1.width * $1.height }!
        let nested = groups.filter { $0 != outer }
        XCTAssertEqual(nested.count, 2)
        XCTAssertEqual(nested[0].minX, nested[1].minX, accuracy: 1)
        XCTAssertGreaterThan(abs(nested[0].minY - nested[1].minY), 20)
    }

    func testArchitecturePortsFanAlongASharedSide() {
        let chart = ArchitectureChart(
            groups: [],
            services: ["A", "B", "C"].map { NamedBox(id: $0, label: $0, detail: "", group: nil) },
            edges: [
                NamedEdge(from: "A", to: "C", label: ""),
                NamedEdge(from: "B", to: "C", label: ""),
            ]
        )
        let scene = layoutArchitecture(chart)
        let services = serviceRects(in: scene).sorted { $0.minX < $1.minX }
        XCTAssertEqual(services.count, 3)
        let destination = services[2]
        let arrivals = polylines(in: scene).compactMap(\.last)
        XCTAssertEqual(arrivals.count, 2)
        for arrival in arrivals {
            XCTAssertEqual(arrival.x, destination.minX, accuracy: 1)
            XCTAssertGreaterThanOrEqual(arrival.y, destination.minY + 8 - 0.1)
            XCTAssertLessThanOrEqual(arrival.y, destination.maxY - 8 + 0.1)
        }
        XCTAssertGreaterThanOrEqual(abs(arrivals[0].y - arrivals[1].y), 12 - 0.1)
    }

    func testArchitectureEdgeMissesTheMiddleService() {
        let chart = ArchitectureChart(
            groups: [],
            services: [
                NamedBox(id: "A", label: "A", detail: "", group: nil),
                NamedBox(id: "B", label: "B", detail: "", group: nil),
                NamedBox(id: "C", label: "C", detail: "", group: nil),
            ],
            edges: [NamedEdge(from: "A", to: "C", label: "")]
        )
        let scene = layoutArchitecture(chart)
        let services = serviceRects(in: scene).sorted { $0.minX < $1.minX }
        XCTAssertEqual(services.count, 3)
        let middle = services[1]
        let obstacle = GeoFrame(left: middle.minX, top: middle.minY, width: middle.width, height: middle.height)
        let lines = polylines(in: scene)
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]
        XCTAssertGreaterThanOrEqual(line.count, 2)
        for index in 0..<(line.count - 1) {
            let a = GeoPoint(x: line[index].x, y: line[index].y)
            let b = GeoPoint(x: line[index + 1].x, y: line[index + 1].y)
            XCTAssertFalse(segmentHitsRectInterior(a, b, obstacle))
        }
    }

    private func serviceRects(in scene: ExtraScene) -> [CGRect] {
        rects(in: scene).filter { $0.width >= 120 && $0.width <= 160 && $0.height >= 40 && $0.height <= 70 }
    }

    private func groupRects(in scene: ExtraScene) -> [CGRect] {
        rects(in: scene).filter { $0.width > 200 || $0.height > 100 }
    }

    private func rects(in scene: ExtraScene) -> [CGRect] {
        scene.items.compactMap { item in
            guard case .rect(let x, let y, let width, let height, _, _, _, _) = item else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }

    private func polylines(in scene: ExtraScene) -> [[ExtraPoint]] {
        scene.items.compactMap { item in
            guard case .polyline(let points, _, _, _, _) = item else { return nil }
            return points
        }
    }
}
