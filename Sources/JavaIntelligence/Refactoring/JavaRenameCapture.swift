import Foundation

/// Names a rename of a local variable or parameter would make refer to something else.
struct JavaRenameCapture {
    let environment: JavaReferenceEnvironment
    let newName: String

    private struct Binding {
        let name: String
        let declaration: Range<Int>
        let visible: Range<Int>
    }

    /// Why renaming the local declared at `declaration` would change what some name refers to, or nil.
    func localProblem(declaration: Range<Int>, source: String, url: URL) async -> String? {
        guard let tree = JavaSyntaxParser().parse(source) else {
            return "The file could not be parsed."
        }
        let bindings = Self.bindings(in: JavaScopeTree(tree: tree, url: url).root)
        let renamed = bindings.filter { $0.declaration == declaration }
        guard !renamed.isEmpty else {
            return "Where the variable is visible could not be worked out."
        }
        for other in bindings where other.name == newName {
            if renamed.contains(where: { $0.visible.contains(other.declaration.lowerBound) }) {
                return "\(newName) is declared where the renamed variable is visible."
            }
            if other.visible.contains(declaration.lowerBound),
               !Self.classBodyBetween(other.declaration, declaration, in: tree) {
                return "\(newName) is already declared here."
            }
        }
        var taken = false
        tree.rootNode.forEachDescendant { node in
            if !taken, Self.isExpressionName(node), node.text == newName,
               renamed.contains(where: { $0.visible.contains(node.startByte) }) {
                taken = true
            }
        }
        if taken {
            return "\(newName) is already used here for something else, which the renamed variable would hide."
        }
        return await hiddenByMember(declaration: declaration, source: source, url: url, tree: tree)
    }

    /// A use of the local inside a class with a field of the new name would find the field.
    private func hiddenByMember(declaration: Range<Int>, source: String, url: URL, tree: JavaSyntaxTree) async -> String? {
        let scopes = JavaClassScopes(tree: tree, url: url, index: environment.index)
        for use in JavaLocalUsages.usages(ofDeclaration: declaration, file: url, source: source, tree: tree) {
            let node = tree.node(inByteRange: use.byteRange)
            for scope in await scopes.enclosing(node) where !scope.body.byteRange.contains(declaration.lowerBound) {
                if await scopes.hasField(newName, in: scope) {
                    return "A class that uses the variable has a field named \(newName), which would hide it."
                }
            }
        }
        return nil
    }

    /// The names of the locals and parameters declared inside `body`.
    static func declaredNames(in body: SyntaxNode, of tree: JavaSyntaxTree, url: URL) -> Set<String> {
        Set(bindings(in: JavaScopeTree(tree: tree, url: url).root)
            .filter { body.byteRange.contains($0.declaration.lowerBound) }
            .map(\.name))
    }

    /// Every identifier written in `node`.
    static func identifiers(in node: SyntaxNode) -> Set<String> {
        var names: Set<String> = []
        node.forEachDescendant { child in
            if child.type == "identifier" {
                names.insert(child.text)
            }
        }
        return names
    }

    private static func bindings(in scope: JavaScopeTree.Scope) -> [Binding] {
        var result: [Binding] = scope.declarations.compactMap { declaration in
            switch declaration.symbol {
            case let .local(name, _, range, _), let .parameter(name, _, range, _):
                return Binding(name: name, declaration: range, visible: declaration.visibleRange)
            default:
                return nil
            }
        }
        for child in scope.children {
            result += bindings(in: child)
        }
        return result
    }

    /// Whether a class body starts between the outer declaration and the inner one, so the inner may reuse the name.
    private static func classBodyBetween(_ outer: Range<Int>, _ inner: Range<Int>, in tree: JavaSyntaxTree) -> Bool {
        var current = tree.node(inByteRange: inner).parent
        while let node = current, !node.byteRange.contains(outer.lowerBound) {
            if node.type == "class_body" {
                return true
            }
            current = node.parent
        }
        return false
    }

    private static let declaringParents: Set<String> = [
        "variable_declarator", "formal_parameter", "catch_formal_parameter", "resource", "method_declaration",
        "enum_constant", "enhanced_for_statement", "instanceof_expression", "record_pattern_component",
        "class_declaration", "interface_declaration", "enum_declaration", "record_declaration",
        "annotation_type_declaration", "annotation_type_element_declaration", "constructor_declaration",
        "compact_constructor_declaration", "marker_annotation", "annotation"
    ]

    private static let nonExpressionParents: Set<String> = [
        "type_pattern", "inferred_parameters", "labeled_statement", "break_statement", "continue_statement",
        "scoped_identifier", "package_declaration", "import_declaration"
    ]

    /// Whether `node` names a variable or a type on its own: not a member after a dot, a method name, a label or the
    /// name being declared.
    static func isExpressionName(_ node: SyntaxNode) -> Bool {
        guard node.type == "identifier", let parent = node.parent, !nonExpressionParents.contains(parent.type) else {
            return false
        }
        func isField(_ name: String) -> Bool { parent.child(byFieldName: name)?.byteRange == node.byteRange }
        if declaringParents.contains(parent.type) {
            return !isField("name")
        }
        switch parent.type {
        case "field_access":
            return !isField("field")
        case "method_invocation":
            return !isField("name")
        case "method_reference":
            return parent.namedChild(at: 0)?.byteRange == node.byteRange
        case "element_value_pair":
            return !isField("key")
        case "lambda_expression":
            return !isField("parameters")
        default:
            return true
        }
    }
}
