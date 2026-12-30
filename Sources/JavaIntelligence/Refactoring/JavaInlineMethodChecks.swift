import Foundation

extension JavaInlineMethod {
    // MARK: - Arguments

    struct ParameterUse {
        let parameter: Int
        let range: Range<Int>
        let isWrite: Bool
    }

    static func parameterUses(of method: Method, in range: Range<Int>, source: String, url: URL) -> [ParameterUse] {
        method.parameters.enumerated().flatMap { position, parameter -> [ParameterUse] in
            let id = JavaSymbolID.local(file: url.standardizedFileURL, declarationRange: parameter.nameRange)
            return JavaLocalUsages.usages(of: id, in: source)
                .filter { $0.kind != .declaration && range.contains($0.byteRange.lowerBound) }
                .map { ParameterUse(parameter: position, range: $0.byteRange, isWrite: $0.kind == .write) }
        }
    }

    /// A literal, `this`, or a local of the caller: its value can't change while the inlined code runs,
    /// and evaluating it has no effect, so it can be written any number of times anywhere.
    static func isImmune(_ argument: SyntaxNode, at site: CallSite) -> Bool {
        let node = argument.unparenthesized
        if node.type.hasSuffix("_literal") || ["true", "false", "this"].contains(node.type) {
            return true
        }
        if node.type == "unary_expression", let operand = node.child(byFieldName: "operand"), operand.type.hasSuffix("_literal") {
            return true
        }
        return node.type == "identifier" && site.visibleLocals.contains(node.text)
    }

    /// Checks that writing each argument where its parameter is used evaluates it the way the call did:
    /// an argument with effects exactly once, never conditionally, in parameter order, and before the
    /// method's own effects and field reads; one that only reads state, before the method's effects.
    static func checkEvaluation(
        of site: CallSite, uses: [ParameterUse], value: SyntaxNode, method: Method
    ) throws {
        let order = evaluationOrder(of: value, uses: uses)
        let anyEffectful = site.arguments.contains { JavaExpressionShape.hasSideEffects($0) }
        for (position, argument) in site.arguments.enumerated() where !isImmune(argument, at: site) {
            let name = method.parameters[position].name
            let own = order.filter { $0.parameter == position }
            let effectful = JavaExpressionShape.hasSideEffects(argument)
            if own.isEmpty {
                throw Refusal("'\(argument.text)' would no longer be evaluated: '\(method.name)' doesn't use '\(name)' in its result.")
            }
            if effectful, own.count > 1 {
                throw Refusal("'\(argument.text)' would be evaluated \(own.count) times.")
            }
            if own.contains(where: { $0.afterEffect }) || (effectful && own.contains(where: { $0.conditional || $0.afterStateRead })) {
                throw Refusal("'\(argument.text)' would be evaluated at a different time than the call evaluates it.")
            }
        }
        if anyEffectful {
            let sequence = order.filter { !isImmune(site.arguments[$0.parameter], at: site) }.map(\.parameter)
            if sequence != sequence.sorted() {
                throw Refusal("The arguments of '\(method.name)' would be evaluated in a different order.")
            }
        }
    }

    private struct Evaluated {
        let parameter: Int
        let afterEffect: Bool
        let afterStateRead: Bool
        let conditional: Bool
    }

    /// The parameter uses of `expression` in the order Java evaluates them.
    private static func evaluationOrder(of expression: SyntaxNode, uses: [ParameterUse]) -> [Evaluated] {
        var walk = EvaluationWalk(byRange: Dictionary(uses.map { ($0.range, $0.parameter) }) { first, _ in first })
        walk.visit(expression, conditional: false)
        return walk.result
    }

    private struct EvaluationWalk {
        private enum Step {
            case visit(SyntaxNode, conditional: Bool)
            case note(SyntaxNode)
        }

        let byRange: [Range<Int>: Int]
        var result: [Evaluated] = []
        private var effects = false
        private var stateRead = false

        init(byRange: [Range<Int>: Int]) {
            self.byRange = byRange
        }

        mutating func visit(_ root: SyntaxNode, conditional: Bool) {
            var stack: [Step] = [.visit(root, conditional: conditional)]
            while let step = stack.popLast() {
                switch step {
                case .note(let node):
                    note(node)
                case .visit(let node, let conditional):
                    if node.type == "identifier", let parameter = byRange[node.byteRange] {
                        result.append(Evaluated(
                            parameter: parameter, afterEffect: effects, afterStateRead: stateRead,
                            conditional: conditional
                        ))
                        continue
                    }
                    stack.append(.note(node))
                    for child in children(of: node, conditional: conditional).reversed() {
                        stack.append(.visit(child.node, conditional: child.conditional))
                    }
                }
            }
        }

        private func children(of node: SyntaxNode, conditional: Bool) -> [(node: SyntaxNode, conditional: Bool)] {
            switch node.type {
            case "binary_expression":
                let shortCircuit = ["&&", "||"].contains(node.operatorText ?? "")
                return [
                    node.child(byFieldName: "left").map { ($0, conditional) },
                    node.child(byFieldName: "right").map { ($0, conditional || shortCircuit) }
                ].compactMap { $0 }
            case "ternary_expression":
                var result = node.child(byFieldName: "condition").map { [($0, conditional)] } ?? []
                result += ["consequence", "alternative"].compactMap {
                    node.child(byFieldName: $0).map { ($0, true) }
                }
                return result
            case "lambda_expression", "switch_expression", "class_body":
                return node.namedChildren.map { ($0, true) }
            default:
                return node.namedChildren.filter { !$0.isComment }.map { ($0, conditional) }
            }
        }

        /// What evaluating `node` itself does, after its operands.
        private mutating func note(_ node: SyntaxNode) {
            switch node.type {
            case "method_invocation", "object_creation_expression", "assignment_expression", "update_expression":
                effects = true
            case "field_access", "array_access":
                stateRead = true
            case "identifier" where byRange[node.byteRange] == nil && node.parent?.type != "method_invocation":
                stateRead = true
            default:
                break
            }
        }
    }

    // MARK: - Names

    /// A field or static import the method names must not be hidden by a caller's local of that name.
    static func checkShadowing(method: Method, site: CallSite, within node: SyntaxNode) throws {
        var free = identifiers(in: node, includingMembers: false)
        free.subtract(method.parameters.map(\.name))
        free.subtract(declaredNames(in: method.body).map(\.name))
        if let hidden = free.intersection(site.visibleLocals).min() {
            throw Refusal("A local '\(hidden)' at a call site would hide the '\(hidden)' that '\(method.name)' uses.")
        }
    }

    /// An argument must not be captured by a lambda parameter or pattern variable of the inlined code.
    static func checkLambdaCapture(_ node: SyntaxNode, arguments: [SyntaxNode]) throws {
        let bound = Set(declaredNames(in: node).map(\.name))
        for argument in arguments {
            if let captured = identifiers(in: argument).intersection(bound).min() {
                throw Refusal("The argument '\(argument.text)' uses '\(captured)', which the inlined code declares too.")
            }
        }
    }

    static func identifiers(in root: SyntaxNode, includingMembers: Bool = true) -> Set<String> {
        var names = Set<String>()
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == "identifier" {
                let parent = node.parent
                let isMember = (parent?.type == "field_access" && parent?.child(byFieldName: "field")?.byteRange == node.byteRange)
                    || (parent?.type == "method_invocation" && parent?.child(byFieldName: "name")?.byteRange == node.byteRange)
                if includingMembers || !isMember { names.insert(node.text) }
            }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
        return names
    }

    struct Declaration {
        let name: String
        let range: Range<Int>
    }

    /// Every local, parameter and pattern variable `node` declares.
    static func declaredNames(in root: SyntaxNode) -> [Declaration] {
        var result: [Declaration] = []
        func add(_ name: SyntaxNode?) {
            if let name, name.type == "identifier" {
                result.append(Declaration(name: name.text, range: name.byteRange))
            }
        }
        var stack = [root]
        while let node = stack.popLast() {
            switch node.type {
            case "variable_declarator", "enhanced_for_statement", "catch_formal_parameter", "resource", "instanceof_expression":
                add(node.child(byFieldName: "name"))
            case "formal_parameter" where node.parent?.parent?.type == "lambda_expression":
                add(node.child(byFieldName: "name"))
            case "lambda_expression":
                if let parameters = node.child(byFieldName: "parameters") {
                    if parameters.type == "identifier" { add(parameters) }
                    if parameters.type == "inferred_parameters" { parameters.namedChildren.forEach { add($0) } }
                }
            case "type_pattern", "record_pattern_component":
                add(node.namedChildren.last)
            case "class_body":
                continue
            default:
                break
            }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
        return result
    }

    static func freshName(_ name: String, taken: inout Set<String>) -> String {
        var suffix = 1
        while taken.contains("\(name)\(suffix)") { suffix += 1 }
        let fresh = "\(name)\(suffix)"
        taken.insert(fresh)
        return fresh
    }

    // MARK: - Tree helpers

    static func bodyStatements(_ body: SyntaxNode) -> [SyntaxNode] {
        body.namedChildren.filter { !$0.isComment }
    }

    static func returnStatements(in root: SyntaxNode) -> [SyntaxNode] {
        var found: [SyntaxNode] = []
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == "return_statement" { found.append(node) }
            for child in node.namedChildren.reversed()
            where child.type != "lambda_expression" && child.type != "class_body" {
                stack.append(child)
            }
        }
        return found
    }

    static func isTrailingBareReturn(_ node: SyntaxNode, of body: SyntaxNode) -> Bool {
        bodyStatements(body).last?.byteRange == node.byteRange && node.namedChildren.allSatisfy(\.isComment)
    }

    static func containsRecursiveCall(to name: String, className: String, in body: SyntaxNode) -> Bool {
        var stack = [body]
        while let node = stack.popLast() {
            if node.type == "method_invocation" || node.type == "method_reference" {
                let receiver = node.type == "method_invocation" ? node.child(byFieldName: "object") : node.namedChild(at: 0)
                let called = node.type == "method_invocation" ? node.child(byFieldName: "name")?.text : node.namedChildren.last?.text
                if called == name, receiver == nil || receiver?.type == "this" || receiver?.text == className {
                    return true
                }
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return false
    }

    static func classBodyRange(around node: SyntaxNode) -> Range<Int>? {
        var current = node.parent
        while let candidate = current {
            if ["class_body", "interface_body", "enum_body", "annotation_type_body"].contains(candidate.type) {
                return candidate.byteRange
            }
            current = candidate.parent
        }
        return nil
    }

    /// The method with its Javadoc and the blank line before it.
    static func removalRange(of method: SyntaxNode, tree: JavaSyntaxTree) -> Range<Int> {
        let bytes = tree.sourceBytes
        var start = method.startByte
        if let comment = method.previousNamedSibling, comment.type == "block_comment", comment.text.hasPrefix("/**") {
            start = comment.startByte
        }
        start = JavaSourceBytes.lineStart(before: start, in: bytes)
        while start > 0 {
            let previous = JavaSourceBytes.lineStart(before: start - 1, in: bytes)
            guard bytes[previous..<start].allSatisfy({ $0 == 10 || $0 == 13 || $0 == 32 || $0 == 9 }) else { break }
            start = previous
        }
        var end = method.endByte
        while end < bytes.count, bytes[end] == 32 || bytes[end] == 9 { end += 1 }
        if end < bytes.count, bytes[end] == 13 { end += 1 }
        if end < bytes.count, bytes[end] == 10 { end += 1 }
        return start..<end
    }

    static func methodDeclaration(for id: JavaSymbolID, in tree: JavaSyntaxTree) -> SyntaxNode? {
        guard case let .method(declaringClass, name, keys) = id else {
            return nil
        }
        let ranges = JavaDeclarationLocator.methodRanges(
            declaringClass: declaringClass, name: name, parameterKeys: keys, isConstructor: false, in: tree
        )
        guard ranges.count == 1, let range = ranges.first else {
            return nil
        }
        return tree.node(atByteOffset: range.lowerBound).ancestor(ofType: "method_declaration")
    }

    static func methodInvocation(at byteOffset: Int, in tree: JavaSyntaxTree) -> SyntaxNode? {
        tree.node(atByteOffset: byteOffset).ancestor(ofType: "method_invocation")
    }

    static func enclosingTypeName(typeDecl: SyntaxNode, tree: JavaSyntaxTree, url: URL) -> String? {
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: url)
        let context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: typeDecl.startByte)
        return context.enclosingTypeQualifiedNames.first
    }
}
