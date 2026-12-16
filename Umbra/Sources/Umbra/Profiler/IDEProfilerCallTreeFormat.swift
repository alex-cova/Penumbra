import Foundation
import JavaIntelligence

/// How a call-tree row reads, after IntelliJ's: the share first (red when hot), then the frame as
/// `package.Class.`**`method`**`(Params)` with the class and parameters dimmed, and, on a row that
/// is closed, how many library calls are folded under it.
enum IDEProfilerCallTreeFormat {
    /// A row at or above this share of its base is drawn red.
    static let hotShare = 30.0

    /// `55.5%`, `< 1 %` below one percent (the way IntelliJ writes it), `0%` for nothing.
    static func percentText(_ percent: Double) -> String {
        if percent <= 0 {
            return "0%"
        }
        if percent < 1 {
            return "< 1 %"
        }
        return String(format: "%.1f%%", percent)
    }

    static func isHot(_ percent: Double) -> Bool { percent >= hotShare }

    /// `+4,414 library calls`, `+1 library call`; nil for none.
    static func libraryCallsText(_ count: Int) -> String? {
        guard count > 0 else {
            return nil
        }
        return "+\(count.formatted()) library \(count == 1 ? "call" : "calls")"
    }

    /// A frame split for drawing: the dimmed part before the name (`java.util.Spliterators.`), the
    /// name, and the dimmed parameter list (`(Consumer)`).
    struct Signature: Equatable {
        var prefix: String
        var name: String
        var parameters: String
    }

    /// The root, `(other)` and a frame with no class keep the plain label of `IDEFlameGraphNSView.label`.
    static func signature(frame: Int32, symbols: JavaProfileSymbols) -> Signature {
        guard frame >= 0 else {
            return Signature(prefix: "", name: IDEFlameGraphNSView.label(frame: frame, symbols: symbols), parameters: "")
        }
        let method = symbols.method(ofFrame: frame)
        return Signature(
            prefix: method.className.isEmpty ? "" : method.className + ".",
            name: method.name,
            parameters: "(" + method.parameters + ")"
        )
    }

    /// For every node, how many nodes below it are library or JDK code (a project frame or a
    /// marker is not). Nodes are created after their parents, so one reverse walk folds each into
    /// its parent; a node a filter left with no samples does not count.
    static func libraryCallCounts(tree: JavaProfileTree, isLibrary: (Int32) -> Bool) -> [Int] {
        var counts = [Int](repeating: 0, count: tree.nodeCount)
        var index = tree.nodeCount - 1
        while index >= 1 {
            if tree.totalCount(of: index) > 0, let parent = tree.parent(of: index) {
                let frame = tree.frame(of: index)
                counts[parent] += counts[index] + (frame >= 0 && isLibrary(frame) ? 1 : 0)
            }
            index -= 1
        }
        return counts
    }
}
