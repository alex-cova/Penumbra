import AppKit
import GitIntelligence
import XCTest
@testable import Umbra

/// The graph column's geometry, over rows laid out by the real `GitGraphLayout`.
final class IDEGitGraphRendererTests: XCTestCase {
    private let metrics = IDEGitGraphMetrics.standard
    private let size = CGSize(width: 140, height: 38)

    private func commit(_ hash: String, parents: [String]) -> GitCommit {
        GitCommit(hash: hash, parents: parents, author: "A", email: "a@x", date: Date(timeIntervalSince1970: 0), refs: [], subject: hash)
    }

    func testLanesAreCentredInTheirColumns() {
        XCTAssertEqual(metrics.x(ofLane: 0), metrics.laneWidth / 2)
        XCTAssertEqual(metrics.x(ofLane: 2), metrics.laneWidth * 2.5)
    }

    func testLanesBeyondTheMaximumShareTheLastColumn() {
        XCTAssertEqual(metrics.x(ofLane: 40), metrics.x(ofLane: metrics.maximumLanes - 1))
        XCTAssertEqual(metrics.width(forLaneCount: 40), metrics.laneWidth * CGFloat(metrics.maximumLanes))
        XCTAssertEqual(metrics.width(forLaneCount: 0), metrics.laneWidth, "an empty graph still has a column")
    }

    func testAStraightSegmentIsAVerticalLine() {
        var layout = GitGraphLayout()
        let rows = layout.append([commit("c", parents: ["b"]), commit("b", parents: ["a"])])
        let straight = rows[1].segments.first { $0.fromLane == $0.toLane }!
        let box = IDEGitGraphRenderer.path(for: straight, size: size, metrics: metrics).boundingBox
        XCTAssertEqual(box.width, 0, accuracy: 0.001)
        XCTAssertGreaterThan(box.height, 0)
    }

    func testAMergeJoinsTwoLanesWithACurveBetweenTheirCentres() {
        var layout = GitGraphLayout()
        // m merges a (first parent) and b (second parent): the second parent opens lane 1.
        let rows = layout.append([commit("m", parents: ["a", "b"]), commit("a", parents: []), commit("b", parents: [])])
        let toSecondParent = rows[0].segments.first { $0.toLane == 1 }!
        let box = IDEGitGraphRenderer.path(for: toSecondParent, size: size, metrics: metrics).boundingBox
        XCTAssertEqual(box.minX, metrics.x(ofLane: 0), accuracy: 0.5)
        XCTAssertEqual(box.maxX, metrics.x(ofLane: 1), accuracy: 0.5)
        XCTAssertEqual(box.minY, size.height / 2, accuracy: 0.5, "it leaves the node at the row's middle")
        XCTAssertEqual(box.maxY, size.height, accuracy: 0.5)
    }

    func testTheNodeIsCentredOnItsLaneAndTheRowMiddle() {
        var layout = GitGraphLayout()
        let rows = layout.append([commit("m", parents: ["a", "b"]), commit("a", parents: []), commit("b", parents: [])])
        let node = IDEGitGraphRenderer.nodeRect(for: rows[2], size: size, metrics: metrics)
        XCTAssertEqual(node.midX, metrics.x(ofLane: rows[2].nodeLane), accuracy: 0.001)
        XCTAssertEqual(node.midY, size.height / 2, accuracy: 0.001)
        XCTAssertEqual(node.width, metrics.nodeDiameter)
    }

    func testDrawingPaintsTheNodeInTheLaneColour() {
        var layout = GitGraphLayout()
        let row = layout.append([commit("a", parents: [])])[0]
        let width = Int(size.width), height = Int(size.height)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return XCTFail("no bitmap context") }
        // Flip so y grows downward like a table cell.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        IDEGitGraphRenderer.draw(row, in: context, size: size, color: { _ in .red })

        let node = IDEGitGraphRenderer.nodeRect(for: row, size: size, metrics: metrics)
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        let offset = (Int(node.midY) * width + Int(node.midX)) * 4
        XCTAssertEqual(data[offset], 255, "red at the node's centre")
        XCTAssertEqual(data[offset + 3], 255)
        XCTAssertEqual(data[3], 0, "the corner stays clear")
    }
}
