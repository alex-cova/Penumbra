import Foundation
import TreeSitter

final class TreeSitterNode {
    let rawValue: TSNode
    /// Keeps a copied tree alive for as long as this node (or a capture derived from it) is used.
    let tree: TreeSitterTree?
    var expressionString: String? {
        if let str = ts_node_string(rawValue) {
            let result = String(cString: str)
            str.deallocate()
            return result
        } else {
            return nil
        }
    }
    /// The grammar's numeric ID for `type`; cheaper to compare than the string.
    var symbol: UInt16 {
        ts_node_symbol(rawValue)
    }
    var type: String? {
        if let str = ts_node_type(rawValue) {
            return String(cString: str)
        } else {
            return nil
        }
    }
    var startByte: ByteCount {
        ByteCount(ts_node_start_byte(rawValue))
    }
    var endByte: ByteCount {
        ByteCount(ts_node_end_byte(rawValue))
    }
    var startPoint: TreeSitterTextPoint {
        TreeSitterTextPoint(ts_node_start_point(rawValue))
    }
    var endPoint: TreeSitterTextPoint {
        TreeSitterTextPoint(ts_node_end_point(rawValue))
    }
    var byteRange: ByteRange {
        ByteRange(from: startByte, to: endByte)
    }
    /// Whether this node is an `ERROR` node (as opposed to merely containing one). Subtrees
    /// rooted here are the parser's error recovery, not real syntax: index extraction prunes them.
    var isError: Bool {
        ts_node_is_error(rawValue)
    }
    /// Whether this node is a missing (zero-width, inserted-by-recovery) token. Never real text.
    var isMissing: Bool {
        ts_node_is_missing(rawValue)
    }
    /// Whether this subtree contains a syntax error or a missing node.
    var hasError: Bool {
        ts_node_has_error(rawValue)
    }
    var parent: TreeSitterNode? {
        getRelationship(using: ts_node_parent)
    }
    var isNamed: Bool { ts_node_is_named(rawValue) }
    var isExtra: Bool { ts_node_is_extra(rawValue) }

    func namedSibling(forward: Bool) -> TreeSitterNode? {
        getRelationship(using: forward ? ts_node_next_named_sibling : ts_node_prev_named_sibling)
    }

    var previousSibling: TreeSitterNode? {
        getRelationship(using: ts_node_prev_sibling)
    }
    var nextSibling: TreeSitterNode? {
        getRelationship(using: ts_node_next_sibling)
    }
    var textRange: TreeSitterTextRange {
        TreeSitterTextRange(startPoint: startPoint, endPoint: endPoint, startByte: startByte, endByte: endByte)
    }
    var childCount: Int {
        Int(ts_node_child_count(rawValue))
    }

    init(node: TSNode, tree: TreeSitterTree? = nil) {
        self.rawValue = node
        self.tree = tree
    }

    func descendantForRange(from startPoint: TreeSitterTextPoint, to endPoint: TreeSitterTextPoint) -> TreeSitterNode {
        let node = ts_node_descendant_for_point_range(rawValue, startPoint.rawValue, endPoint.rawValue)
        return Self(node: node, tree: tree)
    }

    func child(at index: Int) -> Self? {
        if index < childCount {
            let node = ts_node_child(rawValue, UInt32(index))
            return Self(node: node, tree: tree)
        } else {
            return nil
        }
    }
}

private extension TreeSitterNode {
    private func getRelationship(using f: (TSNode) -> TSNode) -> TreeSitterNode? {
        let node = f(rawValue)
        if ts_node_is_null(node) {
            return nil
        } else {
            return TreeSitterNode(node: node, tree: tree)
        }
    }
}

extension TreeSitterNode: Hashable {
    static func == (lhs: TreeSitterNode, rhs: TreeSitterNode) -> Bool {
        lhs.rawValue.id == rhs.rawValue.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue.id)
    }
}

extension TreeSitterNode: CustomDebugStringConvertible {
    var debugDescription: String {
        "[TreeSitterNode startByte=\(startByte) endByte=\(endByte) startPoint=\(startPoint) endPoint=\(endPoint)]"
    }
}
