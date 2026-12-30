import Foundation

/// When and how often Java evaluates a part of a statement. The inline and extract refactorings use it to
/// refuse moves that would change the order, number or conditions of effects.
enum JavaEvaluationSafety {
    /// Whether evaluating `node` itself does something beyond computing a value.
    static func isEffect(_ node: SyntaxNode) -> Bool {
        ["method_invocation", "object_creation_expression", "assignment_expression", "update_expression",
         "array_creation_expression"].contains(node.type)
    }

    /// Whether `node` reads something another statement could change: a field, an array element, or any name
    /// that isn't one of `locals`.
    static func isStateRead(_ node: SyntaxNode, locals: Set<String>) -> Bool {
        // The standard streams are read by nearly every print statement and replaced by next to no one.
        if node.type == "field_access" {
            return !["System.out", "System.err", "System.in"].contains(node.text)
        }
        if node.type == "array_access" {
            return true
        }
        guard node.type == "identifier", !locals.contains(node.text), let parent = node.parent else {
            return false
        }
        // A capitalized name in front of a `.` is a type, not a variable.
        if ["field_access", "method_invocation"].contains(parent.type),
           parent.child(byFieldName: "object")?.byteRange == node.byteRange, node.text.first?.isUppercase == true {
            return false
        }
        if parent.type == "method_invocation", parent.child(byFieldName: "name")?.byteRange == node.byteRange {
            return false
        }
        if parent.type == "field_access", parent.child(byFieldName: "field")?.byteRange == node.byteRange {
            return false
        }
        return true
    }

    /// Whether `node` uses or declares `name` on its own, not as a member of something else or a method name.
    static func isBareUse(_ node: SyntaxNode, of name: String) -> Bool {
        guard node.type == "identifier", node.text == name, let parent = node.parent else {
            return false
        }
        if parent.type == "field_access", parent.child(byFieldName: "field")?.byteRange == node.byteRange {
            return false
        }
        if ["method_invocation", "method_declaration"].contains(parent.type),
           parent.child(byFieldName: "name")?.byteRange == node.byteRange { return false }
        return true
    }

    static func contains(_ node: SyntaxNode, where predicate: (SyntaxNode) -> Bool) -> Bool {
        if predicate(node) {
            return true
        }
        var found = false
        node.forEachDescendant { if predicate($0) { found = true } }
        return found
    }

    /// Whether `child` of `parent` runs other than exactly once when `parent` runs, or under different
    /// exception handling or locking.
    static func isConditional(_ child: SyntaxNode, in parent: SyntaxNode) -> Bool {
        func isField(_ name: String) -> Bool { parent.child(byFieldName: name)?.byteRange == child.byteRange }
        switch parent.type {
        case "lambda_expression", "class_body", "switch_block", "switch_rule", "while_statement", "do_statement",
             "try_statement", "try_with_resources_statement", "synchronized_statement", "catch_clause", "finally_clause":
            return true
        case "for_statement":
            return !isField("init")
        case "enhanced_for_statement":
            return !isField("value")
        case "if_statement", "ternary_expression", "switch_expression":
            return !isField("condition")
        case "assert_statement":
            return true
        case "binary_expression":
            return ["&&", "||"].contains(parent.operatorText ?? "") && isField("right")
        default:
            return false
        }
    }

    /// Whether `node` is evaluated exactly once, unconditionally, each time `statement` runs.
    static func runsExactlyOnce(_ node: SyntaxNode, in statement: SyntaxNode) -> Bool {
        var current = node
        while current.byteRange != statement.byteRange {
            guard let parent = current.parent, !isConditional(current, in: parent) else {
                return false
            }
            current = parent
        }
        return true
    }

    /// Whether something matching `predicate` finishes evaluating inside `statement` before `node` starts.
    static func happens(before node: SyntaxNode, in statement: SyntaxNode, where predicate: (SyntaxNode) -> Bool) -> Bool {
        var found = false
        statement.forEachDescendant { candidate in
            if candidate.endByte <= node.startByte, predicate(candidate) { found = true }
        }
        return found
    }
}
