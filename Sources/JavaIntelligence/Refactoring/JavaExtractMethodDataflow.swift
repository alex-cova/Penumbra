import Foundation

/// What a selection needs from its method and gives back to it: the caller's locals it reads, and the one value
/// the caller needs afterwards. Throws when a new method couldn't keep the program's behavior.
struct JavaExtractMethodDataflow {
    typealias Context = JavaExtractExpression.MethodExtractionContext

    struct Refusal: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    let parameters: [JavaLocalVariable]
    let output: JavaLocalVariable?
    let outputDeclaredInside: Bool

    static func analyze(_ context: Context, index: JavaIndex) async throws -> Self {
        let roots = context.expression.map { [$0] } ?? context.statements
        try checkJumps(in: roots, context: context)
        let outer = await JavaExpressionTyper.resolvingVarLocals(
            context.tree.visibleLocals(atByteOffset: context.selectedRange.lowerBound), context: context.resolutionContext, index: index
        )
        var outerByName: [String: JavaLocalVariable] = [:]
        for local in outer {
            outerByName[local.name] = local
        }
        let uses = usedNames(in: roots)
        let declaredInside = declarations(in: context.statements)
        let neededAfter = namesReadAfter(context, roots: roots)

        let changedOuter = uses.written.filter { outerByName[$0] != nil }
        if context.expression != nil, !changedOuter.isEmpty {
            throw Refusal("The expression assigns a local of the caller, which a method can't do.")
        }
        let outputs = changedOuter.intersection(neededAfter).union(Set(declaredInside.keys).intersection(neededAfter))
        if outputs.count > 1 {
            let names = outputs.sorted().joined(separator: ", ")
            throw Refusal("The selection produces \(names), and a method can return only one value.")
        }
        let result = try output(outputs.first, outer: outerByName, declaredInside: declaredInside, context: context)

        var seen = Set<String>()
        let parameters = outer.filter { local in
            (uses.referenced.contains(local.name) || local.name == result.output?.name && !result.declaredInside)
                && declaredInside[local.name] == nil && seen.insert(local.name).inserted
        }
        return Self(parameters: parameters, output: result.output, outputDeclaredInside: result.declaredInside)
    }

    private static func output(
        _ name: String?, outer: [String: JavaLocalVariable], declaredInside: [String: SyntaxNode], context: Context
    ) throws -> (output: JavaLocalVariable?, declaredInside: Bool) {
        guard let name else {
            return (nil, false)
        }
        if let local = outer[name] {
            guard isAssignedBefore(name, offset: context.selectedRange.lowerBound, method: context.enclosingMethod) else {
                throw Refusal("Give \(name) a value before the selection, so it can be passed in.")
            }
            return (local, false)
        }
        guard let type = declaredInside[name]?.child(byFieldName: "type") else {
            return (nil, false)
        }
        return (JavaLocalVariable(name: name, type: JavaTypeNodeConverter.convert(type)), true)
    }

    private static func usedNames(in roots: [SyntaxNode]) -> (referenced: Set<String>, written: Set<String>) {
        var referenced = Set<String>()
        var written = Set<String>()
        for root in roots {
            visitReferences(root) { node in
                referenced.insert(node.text)
                if JavaLocalUsages.isWrite(node) {
                    written.insert(node.text)
                }
            }
        }
        return (referenced, written)
    }

    private static func declarations(in statements: [SyntaxNode]) -> [String: SyntaxNode] {
        var declared: [String: SyntaxNode] = [:]
        for statement in statements where statement.type == "local_variable_declaration" {
            for declarator in statement.namedChildren(ofType: "variable_declarator") {
                if let name = declarator.child(byFieldName: "name")?.text {
                    declared[name] = statement
                }
            }
        }
        return declared
    }

    /// What the caller reads afterwards: after the selection, or anywhere in a surrounding loop.
    private static func namesReadAfter(_ context: Context, roots: [SyntaxNode]) -> Set<String> {
        let start = context.selectedRange.lowerBound
        let end = context.selectedRange.upperBound
        let repeated = enclosingLoop(of: roots[0], within: context.enclosingMethod)
        var names = Set<String>()
        visitReferences(context.enclosingMethod) { node in
            let selected = node.startByte >= start && node.endByte <= end
            let loops = repeated.map { $0.startByte <= node.startByte && node.endByte <= $0.endByte } ?? false
            if (node.startByte >= end || loops) && !selected && !isAssignmentTarget(node) {
                names.insert(node.text)
            }
        }
        return names
    }

    /// Names used as values: not member names, declarations or method names.
    private static func visitReferences(_ root: SyntaxNode, _ visit: (SyntaxNode) -> Void) {
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == "identifier", let parent = node.parent, !isName(node, of: parent) {
                visit(node)
            }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
    }

    private static func isName(_ node: SyntaxNode, of parent: SyntaxNode) -> Bool {
        let field: String
        switch parent.type {
        case "field_access":
            field = "field"
        case "method_invocation", "variable_declarator", "formal_parameter", "catch_formal_parameter", "enhanced_for_statement":
            field = "name"
        default:
            return false
        }
        return parent.child(byFieldName: field)?.byteRange == node.byteRange
    }

    /// `x = …` discards x's old value, so it doesn't need it.
    private static func isAssignmentTarget(_ node: SyntaxNode) -> Bool {
        guard let parent = node.parent, parent.type == "assignment_expression", parent.operatorText == "=" else {
            return false
        }
        return parent.child(byFieldName: "left")?.byteRange == node.byteRange
    }

    private static func isAssignedBefore(_ name: String, offset: Int, method: SyntaxNode) -> Bool {
        var parameter = false
        method.child(byFieldName: "parameters")?.forEachDescendant { node in
            if node.type == "identifier", node.text == name {
                parameter = true
            }
        }
        if parameter {
            return true
        }
        var assigned = false
        method.forEachDescendant { node in
            if node.endByte <= offset, assigns(name, in: node) {
                assigned = true
            }
        }
        return assigned
    }

    private static func assigns(_ name: String, in node: SyntaxNode) -> Bool {
        if node.type == "variable_declarator", node.child(byFieldName: "name")?.text == name {
            return node.child(byFieldName: "value") != nil || node.parent?.type == "enhanced_for_statement"
        }
        guard node.type == "expression_statement", let assignment = node.namedChild(at: 0) else {
            return false
        }
        return assignment.type == "assignment_expression" && assignment.child(byFieldName: "left")?.text == name
    }

    private static func enclosingLoop(of node: SyntaxNode, within method: SyntaxNode) -> SyntaxNode? {
        var current = node.parent
        var outermost: SyntaxNode?
        let loops = ["while_statement", "do_statement", "for_statement", "enhanced_for_statement", "lambda_expression"]
        while let candidate = current, candidate.byteRange != method.byteRange {
            if loops.contains(candidate.type) {
                outermost = candidate
            }
            current = candidate.parent
        }
        return outermost
    }

    // MARK: - Control flow

    /// A return, or a break, continue or yield whose target stays behind, would not leave the caller from inside
    /// a method.
    private static func checkJumps(in roots: [SyntaxNode], context: Context) throws {
        let returnsAValue = context.statements.count == 1 && context.statements[0].type == "return_statement"
        var pending = roots
        while let node = pending.popLast() {
            switch node.type {
            case "lambda_expression", "class_body":
                continue
            case "return_statement":
                if !(returnsAValue && node.byteRange == context.statements[0].byteRange) {
                    throw Refusal("The selection returns from the method, which the new method couldn't do for its caller.")
                }
            case "break_statement", "continue_statement", "yield_statement":
                let selected = context.selectedRange
                let stays = jumpTarget(of: node).map { $0.startByte >= selected.lowerBound && $0.endByte <= selected.upperBound }
                if stays != true {
                    throw Refusal("The selection jumps out of itself, which a method can't do.")
                }
            default:
                break
            }
            pending.append(contentsOf: node.namedChildren)
        }
    }

    /// The statement a `break`, `continue` or `yield` leaves.
    private static func jumpTarget(of jump: SyntaxNode) -> SyntaxNode? {
        let label = jump.namedChildren.first { $0.type == "identifier" }?.text
        var current = jump.parent
        while let candidate = current {
            if leaves(candidate, jump: jump, label: label) {
                return candidate
            }
            current = candidate.parent
        }
        return nil
    }

    private static func leaves(_ candidate: SyntaxNode, jump: SyntaxNode, label: String?) -> Bool {
        if jump.type == "yield_statement" {
            return candidate.type == "switch_expression"
        }
        if let label {
            return candidate.type == "labeled_statement" && candidate.namedChild(at: 0)?.text == label
        }
        if ["while_statement", "do_statement", "for_statement", "enhanced_for_statement"].contains(candidate.type) {
            return true
        }
        return jump.type == "break_statement" && ["switch_expression", "switch_statement"].contains(candidate.type)
    }

    // MARK: - Exceptions

    /// The exceptions the selection may throw to the caller: what the method declares, plus what surrounding
    /// `try` statements catch.
    static func thrownTypes(around context: Context) -> [String] {
        var types: [String] = []
        func add(_ text: String) {
            if !types.contains(text) {
                types.append(text)
            }
        }
        context.enclosingMethod.namedChildren.first { $0.type == "throws" }?.namedChildren.forEach { add($0.text) }
        var inner = context.expression ?? context.statements.first
        var current = inner?.parent
        while let node = current, node.byteRange != context.enclosingMethod.byteRange {
            if node.type == "try_statement" || node.type == "try_with_resources_statement",
               node.child(byFieldName: "body")?.byteRange == inner?.byteRange {
                caughtTypes(of: node).forEach(add)
            }
            inner = node
            current = node.parent
        }
        return types.filter { !["RuntimeException", "Error"].contains($0) }
    }

    private static func caughtTypes(of statement: SyntaxNode) -> [String] {
        statement.namedChildren.filter { $0.type == "catch_clause" }.flatMap { clause -> [String] in
            let parameter = clause.namedChildren.first { $0.type == "catch_formal_parameter" }
            let types = parameter?.namedChildren.first { $0.type == "catch_type" }
            return types?.namedChildren.map(\.text) ?? []
        }
    }
}
