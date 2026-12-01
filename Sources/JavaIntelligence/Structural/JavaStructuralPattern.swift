import Foundation

/// A pattern's text parsed as Java in the place it can stand: wrapped in a class, a method, a field.
///
/// Placeholders are ordinary Java identifiers (`$x$` is legal), so tree-sitter parses them wherever a name, an
/// expression or a type is allowed. Where Java wants a statement or a parameter, write what IntelliJ does:
/// `$st$;` for a statement, `$Type$ $name$` for a parameter.
final class JavaStructuralParsedPattern {
    enum Context: String {
        case expression, statements, members, typeDeclaration, type

        var title: String {
            switch self {
            case .expression: return "expression"
            case .statements: return "statements"
            case .members: return "class members"
            case .typeDeclaration: return "type declaration"
            case .type: return "type"
            }
        }
    }

    let context: Context
    let tree: JavaSyntaxTree
    /// The pattern's top-level nodes: one expression, a run of statements or members, a declaration, a type.
    let items: [SyntaxNode]
    let variables: [String]

    private init(context: Context, tree: JavaSyntaxTree, items: [SyntaxNode]) {
        self.context = context
        self.tree = tree
        self.items = items
        var seen = Set<String>()
        var names: [String] = []
        var stack = items.reversed().map { $0 }
        while let node = stack.popLast() {
            if let name = Self.placeholderName(node), seen.insert(name).inserted { names.append(name) }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
        variables = names
    }

    // MARK: - Placeholders

    /// `x` for an identifier or type identifier spelled `$x$`.
    static func placeholderName(_ node: SyntaxNode) -> String? {
        guard node.type == "identifier" || node.type == "type_identifier" else { return nil }
        return placeholderName(text: node.text)
    }

    static func placeholderName(text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 3, scalars.first == "$", scalars.last == "$" else { return nil }
        let inner = scalars.dropFirst().dropLast()
        guard let first = inner.first, first == "_" || CharacterSet.letters.contains(first),
              inner.allSatisfy({ $0 == "_" || CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return String(String.UnicodeScalarView(inner))
    }

    // MARK: - Parsing

    static func parse(_ text: String) throws -> JavaStructuralParsedPattern {
        let pattern = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { throw JavaStructuralError.emptyPattern }
        var order: [Context]
        if startsWithTypeDeclaration(pattern) {
            order = [.typeDeclaration]
        } else if startsWithMemberModifier(pattern) {
            // `private int x;` is also a legal local variable to the grammar, but nobody writes it as one.
            order = [.members, .statements]
        } else if pattern.hasSuffix(";") || pattern.hasSuffix("}") {
            order = [.statements, .members]
        } else {
            order = [.expression, .type]
        }
        // Anything else that parses, so a pattern that is unusual but fine is not refused.
        order += [.expression, .statements, .members, .type, .typeDeclaration].filter { !order.contains($0) }

        for context in order {
            if let parsed = parse(pattern, as: context) { return parsed }
        }
        throw JavaStructuralError.invalidPattern(
            "This is not Java that fits an expression, statements, class members or a type. "
                + "Write a statement as $st$; and a parameter as $Type$ $name$."
        )
    }

    private static func startsWithMemberModifier(_ pattern: String) -> Bool {
        pattern.range(
            of: #"^\s*(@\w+(\([^)]*\))?\s+)*(public|protected|private|static|abstract|native|transient|volatile|default|synchronized(?!\s*\())\b"#,
            options: .regularExpression
        ) != nil
    }

    private static func startsWithTypeDeclaration(_ pattern: String) -> Bool {
        pattern.range(
            of: #"^\s*((public|protected|private|abstract|final|static|sealed|non-sealed|strictfp|@\w+(\([^)]*\))?)\s+)*(class|interface|enum|record|@interface)\b"#,
            options: .regularExpression
        ) != nil
    }

    private static func parse(_ pattern: String, as context: Context) -> JavaStructuralParsedPattern? {
        let wrapped: String
        switch context {
        case .expression: wrapped = "class __P { void __m() { Object __o = \(pattern); } }"
        case .statements: wrapped = "class __P { void __m() {\n\(pattern)\n} }"
        case .members: wrapped = "class __P {\n\(pattern)\n}"
        case .typeDeclaration: wrapped = pattern
        case .type: wrapped = "class __P { \(pattern) __v; }"
        }
        guard let tree = JavaSyntaxParser().parse(wrapped), !tree.rootNode.hasError else { return nil }
        let items: [SyntaxNode]
        switch context {
        case .expression:
            guard let declaration = firstNode(ofType: "local_variable_declaration", in: tree.rootNode),
                  let value = declaration.firstNamedChild(ofType: "variable_declarator")?.child(byFieldName: "value") else { return nil }
            items = [value]
        case .statements:
            guard let method = firstNode(ofType: "method_declaration", in: tree.rootNode),
                  let block = method.child(byFieldName: "body") else { return nil }
            items = block.namedChildren.filter { !isComment($0) }
        case .members:
            guard let body = firstNode(ofType: "class_body", in: tree.rootNode) else { return nil }
            items = body.namedChildren.filter { !isComment($0) }
        case .typeDeclaration:
            items = tree.rootNode.namedChildren.filter { $0.type.hasSuffix("_declaration") }
        case .type:
            guard let field = firstNode(ofType: "field_declaration", in: tree.rootNode), let type = field.child(byFieldName: "type") else { return nil }
            items = [type]
        }
        guard !items.isEmpty else { return nil }
        return JavaStructuralParsedPattern(context: context, tree: tree, items: items)
    }

    static func isComment(_ node: SyntaxNode) -> Bool {
        node.type == "line_comment" || node.type == "block_comment"
    }

    private static func firstNode(ofType type: String, in root: SyntaxNode) -> SyntaxNode? {
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == type { return node }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
        return nil
    }
}
