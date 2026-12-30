import Foundation

extension JavaInlineMethod {
    // MARK: - A method that returns a value

    /// What typing the returned expression needs.
    typealias Typing = (context: JavaResolutionContext, index: JavaIndex)

    static func inlineExpression(
        _ site: CallSite, method: Method, source: String, url: URL, typing: Typing
    ) async throws -> Replacement {
        let statements = bodyStatements(method.body)
        guard statements.count == 1, statements[0].type == "return_statement",
              let value = statements[0].namedChildren.first(where: { !$0.isComment }) else {
            throw Refusal("'\(method.name)' does more than return a value, so it can't be inlined into an expression.")
        }
        let uses = parameterUses(of: method, in: value.byteRange, source: source, url: url)
        if uses.contains(where: \.isWrite) {
            throw Refusal("'\(method.name)' assigns to one of its parameters inside the returned expression.")
        }
        try checkEvaluation(of: site, uses: uses, value: value, method: method)
        try checkShadowing(method: method, site: site, within: value)
        try checkLambdaCapture(value, arguments: site.arguments)

        var edits: [Range<Int>: String] = [:]
        for use in uses {
            edits[use.range] = parenthesized(site.arguments[use.parameter])
        }
        var expression = applying(edits, to: value.byteRange, source: source)

        let returnType = method.returnTypeText ?? ""
        let locals = method.parameters.map { parameter in
            JavaLocalVariable(name: parameter.name, type: typeReference(of: parameter, in: method))
        }
        let actual = await JavaExpressionTyper.typeOfExpression(value.text, locals: locals, context: typing.context, index: typing.index)
            .map { compactTypeName(JavaCompletionItemFactory.display($0.type)) }
        var casted = false
        if actual != compactTypeName(returnType), !keepsType(at: site.invocation, returnType: returnType) {
            let isPrimitiveOrString = primitiveTypes.contains(returnType) || compactTypeName(returnType) == "String"
            let mentionsVariable = method.typeVariables.contains { returnType.contains($0) }
            guard isPrimitiveOrString || (!returnType.contains("<") && !mentionsVariable) else {
                throw Refusal("The result type \(returnType) of '\(method.name)' can't be kept at this call.")
            }
            expression = "((\(returnType)) \(isPrimary(value) ? expression : "(\(expression))"))"
            casted = true
        }

        if let statement = site.invocation.parent, statement.type == "expression_statement" {
            if !casted, statementExpressions.contains(value.type) {
                return Replacement(range: statement.byteRange, text: expression + ";")
            }
            guard !JavaExpressionShape.hasSideEffects(value), site.arguments.allSatisfy({ isImmune($0, at: site) }) else {
                throw Refusal("The result of this call of '\(method.name)' is unused, and its value can't stand as a statement.")
            }
            return Replacement(range: statement.byteRange, text: "")
        }
        if !casted, !isPrimary(value) { expression = "(\(expression))" }
        return Replacement(range: site.invocation.byteRange, text: expression)
    }

    private static let statementExpressions: Set<String> = [
        "method_invocation", "object_creation_expression", "assignment_expression", "update_expression"
    ]

    private static let primitiveTypes: Set<String> = ["boolean", "byte", "char", "short", "int", "long", "float", "double"]

    /// Whether the call's place already converts its value to exactly `returnType`, as the method's `return` did.
    private static func keepsType(at invocation: SyntaxNode, returnType: String) -> Bool {
        guard let parent = invocation.parent else {
            return false
        }
        if parent.type == "variable_declarator", parent.child(byFieldName: "value")?.byteRange == invocation.byteRange,
           let type = parent.parent?.child(byFieldName: "type") {
            return compactTypeName(type.text) == compactTypeName(returnType)
        }
        if parent.type == "return_statement", let enclosing = invocation.ancestor(ofType: "method_declaration"),
           invocation.ancestor(ofType: "lambda_expression").map({ $0.startByte < enclosing.startByte }) != false {
            return enclosing.child(byFieldName: "type").map { compactTypeName($0.text) } == compactTypeName(returnType)
        }
        return false
    }

    private static func compactTypeName(_ text: String) -> String {
        text.filter { !$0.isWhitespace }.replacingOccurrences(of: "java.lang.", with: "")
    }

    private static func typeReference(of parameter: Parameter, in method: Method) -> JavaTypeRef {
        let list = method.node.child(byFieldName: "parameters")
        let node = list?.namedChildren.first { $0.child(byFieldName: "name")?.byteRange == parameter.nameRange }
        return node?.child(byFieldName: "type").map(JavaTypeNodeConverter.convert)
            ?? .unresolved(simpleName: parameter.typeText, arguments: [])
    }

    // MARK: - A void method

    static func inlineStatements(
        _ site: CallSite, method: Method, source: String, url: URL, tree: JavaSyntaxTree
    ) throws -> Replacement {
        guard let statement = site.invocation.parent, statement.type == "expression_statement" else {
            throw Refusal("'\(method.name)' returns nothing, so this call can't be inlined.")
        }
        var statements = bodyStatements(method.body)
        if let last = statements.last, last.type == "return_statement" {
            statements.removeLast()
        }
        try checkShadowing(method: method, site: site, within: method.body)
        try checkLambdaCapture(method.body, arguments: site.arguments)

        var rewrite = BodyRewrite(taken: site.visibleLocals.union(identifiers(in: method.body)))
        for argument in site.arguments {
            rewrite.taken.formUnion(identifiers(in: argument))
        }
        try renameClashingLocals(of: method, at: site, source: source, url: url, into: &rewrite)
        try passArguments(of: method, at: site, source: source, url: url, into: &rewrite)

        let bytes = tree.sourceBytes
        let body = statements.map { node in
            reindented(applying(rewrite.edits, to: node.byteRange, source: source), from: node, bytes: bytes)
        }
        let isBlock = statement.parent.map { ["block", "constructor_body", "switch_block_statement_group"].contains($0.type) } ?? false
        let declares = !rewrite.declarations.isEmpty || !declaredNames(in: method.body).isEmpty
        let single = statements.count == 1 && statements.first?.type == "expression_statement" && rewrite.declarations.isEmpty
        return statementReplacement(
            for: statement, lines: rewrite.declarations + body,
            layout: BodyLayout(isBlock: isBlock, declares: declares, isSingleExpression: single), bytes: bytes
        )
    }

    /// Edits the body needs at one call site, and the locals that hold arguments it can't substitute.
    private struct BodyRewrite {
        var taken: Set<String>
        var edits: [Range<Int>: String] = [:]
        var declarations: [String] = []
    }

    private struct BodyLayout {
        let isBlock: Bool
        let declares: Bool
        let isSingleExpression: Bool
    }

    /// Locals the body declares that already exist at the call site get a new name.
    private static func renameClashingLocals(
        of method: Method, at site: CallSite, source: String, url: URL, into rewrite: inout BodyRewrite
    ) throws {
        for declaration in declaredNames(in: method.body) where site.visibleLocals.contains(declaration.name) {
            let fresh = freshName(declaration.name, taken: &rewrite.taken)
            let local = JavaSymbolID.local(file: url.standardizedFileURL, declarationRange: declaration.range)
            let usages = JavaLocalUsages.usages(of: local, in: source)
            guard !usages.isEmpty else {
                throw Refusal("The local '\(declaration.name)' in '\(method.name)' clashes with one at a call site.")
            }
            for usage in usages {
                rewrite.edits[usage.byteRange] = fresh
            }
        }
    }

    /// Substitutes arguments as text where that keeps their value; the others become locals.
    private static func passArguments(
        of method: Method, at site: CallSite, source: String, url: URL, into rewrite: inout BodyRewrite
    ) throws {
        let uses = parameterUses(of: method, in: method.body.byteRange, source: source, url: url)
        for (position, parameter) in method.parameters.enumerated() {
            let argument = site.arguments[position]
            let ownUses = uses.filter { $0.parameter == position }
            if !ownUses.contains(where: \.isWrite), isImmune(argument, at: site) {
                for use in ownUses {
                    rewrite.edits[use.range] = parenthesized(argument)
                }
                continue
            }
            if method.typeVariables.contains(where: { parameter.typeText.contains($0) }) {
                throw Refusal("The type \(parameter.typeText) of '\(parameter.name)' only exists inside '\(method.name)'.")
            }
            var name = parameter.name
            if site.visibleLocals.contains(name) || identifiers(in: argument).contains(name) {
                name = freshName(name, taken: &rewrite.taken)
                for use in ownUses {
                    rewrite.edits[use.range] = name
                }
            }
            rewrite.declarations.append("\(parameter.typeText) \(name) = \(argument.text);")
        }
    }

    private static func statementReplacement(
        for statement: SyntaxNode, lines: [String], layout: BodyLayout, bytes: [UInt8]
    ) -> Replacement {
        if lines.isEmpty {
            return layout.isBlock
                ? Replacement(range: JavaSourceBytes.removalRange(of: statement), text: "")
                : Replacement(range: statement.byteRange, text: "{}")
        }
        let indent = JavaSourceBytes.leadingWhitespace(ofLineContaining: statement.startByte, in: bytes)
        if layout.declares || (!layout.isBlock && !layout.isSingleExpression) {
            let inner = indent + "    "
            let block = lines.map { indented($0, by: inner) }.joined(separator: "\n")
            return Replacement(range: statement.byteRange, text: "{\n\(block)\n\(indent)}")
        }
        let text = lines.enumerated().map { position, line in
            position == 0 ? line.replacingOccurrences(of: "\n", with: "\n" + indent) : indented(line, by: indent)
        }.joined(separator: "\n")
        return Replacement(range: statement.byteRange, text: text)
    }

    /// The statement's text with the indentation of its own first line taken off the later lines.
    private static func reindented(_ text: String, from node: SyntaxNode, bytes: [UInt8]) -> String {
        let original = JavaSourceBytes.leadingWhitespace(ofLineContaining: node.startByte, in: bytes)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return lines.enumerated().map { position, line in
            position > 0 && line.hasPrefix(original) ? String(line.dropFirst(original.count)) : line
        }.joined(separator: "\n")
    }

    private static func indented(_ text: String, by indent: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? String($0) : indent + $0 }
            .joined(separator: "\n")
    }

    // MARK: - Text

    private static func applying(_ edits: [Range<Int>: String], to range: Range<Int>, source: String) -> String {
        var bytes = Array(Array(source.utf8)[range])
        for (edit, text) in edits.filter({ range.contains($0.key.lowerBound) }).sorted(by: { $0.key.lowerBound > $1.key.lowerBound }) {
            bytes.replaceSubrange((edit.lowerBound - range.lowerBound)..<(edit.upperBound - range.lowerBound), with: Array(text.utf8))
        }
        // Slices at node boundaries and replacement strings are valid UTF-8.
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isPrimary(_ node: SyntaxNode) -> Bool {
        if node.type.hasSuffix("_literal") {
            return true
        }
        return ["identifier", "this", "true", "false", "field_access", "method_invocation", "array_access",
                "parenthesized_expression", "object_creation_expression"].contains(node.type)
    }

    private static func parenthesized(_ argument: SyntaxNode) -> String {
        isPrimary(argument) ? argument.text : "(\(argument.text))"
    }
}
