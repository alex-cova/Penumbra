import Foundation

public enum GitGraphAnchor: Sendable, Hashable {
    case top
    case center
    case bottom
}

public struct GitGraphSegment: Sendable, Hashable {
    public let fromLane: Int
    public let fromAnchor: GitGraphAnchor
    public let toLane: Int
    public let toAnchor: GitGraphAnchor
    public let colorIndex: Int
}

public struct GitGraphRow: Sendable, Hashable {
    public let nodeLane: Int
    public let colorIndex: Int
    public let isMerge: Bool
    public let segments: [GitGraphSegment]
    public let laneCount: Int
    /// The commit HEAD names (see ``GitGraphLayout/headHash``).
    public let isHead: Bool
    /// The uncommitted-changes row ``GitGraphLayout/appendWorkingTree(parent:)`` lays out: drawn dashed.
    public let isWorkingTree: Bool

    /// A node with no lines, for a list that is a search result rather than ancestry: the commits shown
    /// are not neighbours, so no line may join them.
    public static func isolated(isMerge: Bool, isHead: Bool = false, colorIndex: Int = 0) -> GitGraphRow {
        GitGraphRow(
            nodeLane: 0, colorIndex: colorIndex, isMerge: isMerge, segments: [], laneCount: 1,
            isHead: isHead, isWorkingTree: false
        )
    }
}

/// Incremental lane assignment for a commit graph. Feed commits in `--date-order` (children
/// before parents); later pages continue the same graph.
public struct GitGraphLayout: Sendable {
    private struct Lane: Sendable {
        var expecting: String
        var color: Int
    }

    private var lanes: [Lane?] = []
    private var nextColor = 0

    /// The commit HEAD names: its row is flagged `isHead`.
    public var headHash: String?

    public init(headHash: String? = nil) {
        self.headHash = headHash
    }

    /// The hash the working-tree row stands for. It never collides with a commit id.
    public static let workingTreeHash = "working-tree"

    /// Lays out the uncommitted-changes row: a node on top of `parent` (HEAD), joined to it by a line
    /// drawn dashed. Feed it before any commit, since it is newer than all of them.
    public mutating func appendWorkingTree(parent: String?) -> GitGraphRow {
        append(
            GitCommit(
                hash: Self.workingTreeHash, parents: parent.map { [$0] } ?? [], author: "", email: "",
                date: .distantFuture, refs: [], subject: ""
            ),
            isWorkingTree: true
        )
    }

    public mutating func append(_ commits: [GitCommit]) -> [GitGraphRow] {
        var rows: [GitGraphRow] = []
        rows.reserveCapacity(commits.count)
        for commit in commits { rows.append(append(commit, isWorkingTree: false)) }
        return rows
    }

    private mutating func allocateColor() -> Int {
        defer { nextColor += 1 }
        return nextColor
    }

    private mutating func firstFreeSlot() -> Int {
        if let free = lanes.firstIndex(where: { $0 == nil }) { return free }
        lanes.append(nil)
        return lanes.count - 1
    }

    private mutating func append(_ commit: GitCommit, isWorkingTree: Bool) -> GitGraphRow {
        var segments: [GitGraphSegment] = []
        let before = lanes

        let expecting = lanes.indices.filter { lanes[$0]?.expecting == commit.hash }
        let nodeLane: Int
        let nodeColor: Int
        if let first = expecting.first, let lane = lanes[first] {
            nodeLane = first
            nodeColor = lane.color
        } else {
            nodeLane = firstFreeSlot()
            nodeColor = allocateColor()
        }

        // Lanes waiting for this commit converge on the node.
        for index in expecting {
            if let lane = before[index] {
                segments.append(GitGraphSegment(fromLane: index, fromAnchor: .top, toLane: nodeLane, toAnchor: .center, colorIndex: lane.color))
            }
            lanes[index] = nil
        }

        // Lanes not involved with this commit pass straight through.
        for index in before.indices where !expecting.contains(index) {
            if let lane = before[index] {
                segments.append(GitGraphSegment(fromLane: index, fromAnchor: .top, toLane: index, toAnchor: .bottom, colorIndex: lane.color))
            }
        }

        // Parents: the first continues in the node's lane, the rest branch off or join existing lanes.
        for (position, parent) in commit.parents.enumerated() {
            // Only a later parent joins a lane that already waits for it. The first parent always keeps
            // the node's own lane, so two lanes may wait for one commit; they converge, leftmost wins,
            // when it arrives (as `git log --graph` draws it).
            if position > 0, let existing = lanes.indices.first(where: { lanes[$0]?.expecting == parent }), let lane = lanes[existing] {
                segments.append(GitGraphSegment(fromLane: nodeLane, fromAnchor: .center, toLane: existing, toAnchor: .bottom, colorIndex: lane.color))
                continue
            }
            let target: Int
            let color: Int
            if position == 0 {
                if nodeLane >= lanes.count { lanes.append(nil) }
                target = nodeLane
                color = nodeColor
            } else {
                target = firstFreeSlot()
                color = allocateColor()
            }
            lanes[target] = Lane(expecting: parent, color: color)
            segments.append(GitGraphSegment(fromLane: nodeLane, fromAnchor: .center, toLane: target, toAnchor: .bottom, colorIndex: color))
        }

        let laneCountForRow = max(before.count, lanes.count, nodeLane + 1)
        while let last = lanes.last, last == nil { lanes.removeLast() }

        return GitGraphRow(
            nodeLane: nodeLane,
            colorIndex: nodeColor,
            isMerge: commit.parents.count > 1,
            segments: segments,
            laneCount: laneCountForRow,
            isHead: !isWorkingTree && headHash == commit.hash,
            isWorkingTree: isWorkingTree
        )
    }
}
