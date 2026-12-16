import EditorIntelligence
import LanguageSyntax
import TreeSitterKotlin

/// File-local Kotlin bindings. No classpath, type inference or resolution of arbitrary receivers.
///
/// Locals and parameters always win, as in Kotlin. A name that resolves to a class member or a
/// file-level property is left to syntax when a lambda or extension receiver could supply the same
/// name, and `this.` is trusted only outside such receivers. Primary constructor parameters are
/// visible in default values, property initializers, initializer blocks and delegation specifiers.
/// Destructured names, loop variables and `when` subjects are declared after their initializer.
public struct KotlinSemanticTokenProvider: SemanticTokenProviding {
    /// Standard-library calls whose trailing lambda takes no receiver. Their lambdas keep outer
    /// members unambiguous. Every other lambda is assumed to have a receiver.
    static let lambdasWithoutReceiver: Set<String> = [
        "let", "also", "takeIf", "takeUnless", "forEach", "forEachIndexed", "onEach", "onEachIndexed",
        "map", "mapIndexed", "mapNotNull", "mapIndexedNotNull", "flatMap", "filter", "filterNot",
        "filterIndexed", "filterIsInstance", "any", "all", "none", "count", "first", "firstOrNull", "last",
        "lastOrNull", "find", "findLast", "single", "singleOrNull", "indexOfFirst", "indexOfLast", "partition",
        "groupBy", "associate", "associateBy", "associateWith", "sortedBy", "sortedByDescending", "sortBy",
        "sortByDescending", "sumOf", "maxByOrNull", "minByOrNull", "maxOf", "minOf", "fold", "foldIndexed",
        "reduce", "reduceIndexed", "zip", "windowed", "chunked", "distinctBy", "takeWhile", "dropWhile",
        "removeIf", "removeAll", "retainAll", "getOrElse", "getOrPut", "compareBy", "repeat", "lazy",
        "require", "check", "requireNotNull", "checkNotNull"
    ]

    public init() {}

    public func semanticHighlights(forSource source: String) async -> [SemanticHighlight]? {
        guard !Task.isCancelled, let tree = SyntaxParser(language: tree_sitter_kotlin()).parse(source),
              !Task.isCancelled else { return nil }
        let walker = KotlinBindingWalker()
        walker.run(tree.rootNode)
        guard !Task.isCancelled else { return nil }

        // Declarations can be visited after the uses that follow them, so sort before converting.
        // Offsets then advance once, even on a single very long line.
        let records = walker.records.sorted { $0.start < $1.start }
        let ascii = source.utf8.count == source.utf16.count
        var byte = 0
        var units = 0
        func offset(_ end: Int) -> Int {
            if ascii { return end }
            while byte < end {
                let value = tree.sourceBytes[byte]
                if value & 0xC0 != 0x80 { units += value >= 0xF0 ? 2 : 1 }
                byte += 1
            }
            return units
        }

        var tokens: [SemanticHighlight] = []
        tokens.reserveCapacity(records.count)
        var lastEnd = -1
        for record in records where record.start >= lastEnd {
            let start = offset(record.start)
            tokens.append(SemanticHighlight(range: start..<offset(record.end), highlightName: record.role))
            lastEnd = record.end
        }
        return Task.isCancelled ? nil : tokens
    }
}

/// One pass over a Kotlin tree. Used by a single call, never shared.
private final class KotlinBindingWalker {
    struct Record {
        let start: Int
        let end: Int
        let role: String
    }

    private enum ScopeKind { case file, member, local }

    private(set) var records: [Record] = []
    private var scopes: [[String: String]] = [[:]]
    private var kinds: [ScopeKind] = [.file]
    /// Scope indices that may bring an implicit receiver, innermost last.
    private var receivers: [Int] = []
    private var classScope: Int?
    /// The current class's primary constructor parameters, for initializer code only.
    private var constructorBindings: [String: String]?
    /// Whether the property that owns the next getter or setter has a receiver type.
    private var accessorHasReceiver = false

    /// An empty role hides a name from outer scopes without emitting a token, as for `field`.
    private static let suppressed = ""

    func run(_ root: SyntaxNode) {
        predeclare(root, base: "variable.package")
        walk(root, depth: 0)
    }

    // MARK: Scopes

    private func push(_ kind: ScopeKind) {
        scopes.append([:])
        kinds.append(kind)
    }

    private func pop() {
        scopes.removeLast()
        kinds.removeLast()
    }

    private func declare(_ name: String, _ role: String) {
        scopes[scopes.count - 1][name] = role
    }

    private func hasReceiver(above index: Int) -> Bool {
        guard let innermost = receivers.last else { return false }
        return innermost > index
    }

    private func lookup(_ name: String) -> String? {
        for index in scopes.indices.reversed() {
            guard let role = scopes[index][name] else { continue }
            if kinds[index] != .local {
                // A receiver could own the same name, or the member belongs to an enclosing class.
                if hasReceiver(above: index) { return nil }
                if kinds[index] == .member, index != classScope { return nil }
            }
            return role.isEmpty ? nil : role
        }
        return nil
    }

    private func withConstructorScope(_ body: () -> Void) {
        guard let constructorBindings else { return body() }
        push(.local)
        scopes[scopes.count - 1] = constructorBindings
        body()
        pop()
    }

    // MARK: Declarations

    private func emit(_ id: SyntaxNode, _ role: String) {
        guard !role.isEmpty, !id.byteRange.isEmpty else { return }
        records.append(Record(start: id.startByte, end: id.endByte, role: role))
    }

    private func identifier(_ node: SyntaxNode) -> SyntaxNode? {
        node.namedChildren.first { $0.type == "simple_identifier" }
    }

    private func bindingKind(_ node: SyntaxNode) -> String? {
        node.firstNamedChild(ofType: "binding_pattern_kind")?.text
    }

    /// A `val` or `var` property or constructor property. Extension properties are left to syntax.
    private func binding(_ node: SyntaxNode, base: String) -> (SyntaxNode, String)? {
        guard node.firstNamedChild(ofType: "receiver_type") == nil else { return nil }
        let variable = node.firstNamedChild(ofType: "variable_declaration")
        guard let id = identifier(variable ?? node),
              variable != nil || node.type == "class_parameter",
              let kind = bindingKind(node) else { return nil }
        return (id, kind == "var" ? base + ".mutable" : base)
    }

    private func predeclare(_ node: SyntaxNode, base: String) {
        for child in node.namedChildren where child.type == "property_declaration" || child.type == "class_parameter" {
            if Task.isCancelled { return }
            if let (id, role) = binding(child, base: base) { declare(id.text, role) }
        }
    }

    /// Declares the names of a `variable_declaration` or `multi_variable_declaration`, skipping `_`.
    private func declareVariables(_ node: SyntaxNode, role: String) {
        let variables = node.type == "variable_declaration" ? [node] : node.namedChildren(ofType: "variable_declaration")
        for variable in variables {
            guard let id = identifier(variable), id.text != "_" else { continue }
            emit(id, role)
            declare(id.text, role)
        }
    }

    /// Lambdas passed to calls outside the allow-list may have a receiver.
    private func lambdaHasNoReceiver(_ lambda: SyntaxNode) -> Bool {
        var call = lambda.parent
        if call?.type == "annotated_lambda" { call = call?.parent }
        if call?.type == "call_suffix" { call = call?.parent }
        guard let call, call.type == "call_expression", var callee = call.namedChild(at: 0) else { return false }
        if callee.type == "navigation_expression" {
            guard let suffix = callee.namedChildren.last, suffix.type == "navigation_suffix",
                  let name = suffix.firstNamedChild(ofType: "simple_identifier") else { return false }
            callee = name
        }
        return callee.type == "simple_identifier"
            && KotlinSemanticTokenProvider.lambdasWithoutReceiver.contains(callee.text)
    }

    // MARK: Walk

    private func walkClass(_ node: SyntaxNode, depth: Int) {
        let savedClass = classScope
        let savedConstructor = constructorBindings
        push(.member)
        classScope = scopes.count - 1
        constructorBindings = [:]
        defer {
            pop()
            classScope = savedClass
            constructorBindings = savedConstructor
        }
        for child in node.namedChildren
        where child.type == "primary_constructor" || child.type == "class_body" || child.type == "enum_class_body" {
            predeclare(child, base: "property.instance")
        }
        for child in node.namedChildren {
            if Task.isCancelled { return }
            switch child.type {
            case "primary_constructor":
                walkPrimaryConstructor(child, depth: depth + 1)
            case "delegation_specifier":
                withConstructorScope { walk(child, depth: depth + 1) }
            default:
                walk(child, depth: depth + 1)
            }
        }
    }

    private func walkPrimaryConstructor(_ node: SyntaxNode, depth: Int) {
        for parameter in node.namedChildren {
            guard parameter.type == "class_parameter" else {
                walk(parameter, depth: depth + 1)
                continue
            }
            guard let id = identifier(parameter) else { continue }
            let kind = bindingKind(parameter)
            let role = kind == nil ? "variable.parameter"
                : (kind == "var" ? "property.instance.mutable" : "property.instance")
            emit(id, role)
            // A default value sees only the parameters before it.
            withConstructorScope {
                for child in parameter.namedChildren where child.byteRange != id.byteRange {
                    walk(child, depth: depth + 2)
                }
            }
            constructorBindings?[id.text] = role
        }
    }

    private func walk(_ node: SyntaxNode, depth: Int) {
        guard depth <= 160, !Task.isCancelled, !node.isError else { return }
        let kind = node.type
        if kind == "class_declaration" || kind == "object_declaration" || kind == "companion_object" {
            walkClass(node, depth: depth)
            return
        }

        let scoped: Bool
        switch kind {
        case "function_declaration", "statements", "lambda_literal", "for_statement", "catch_block",
             "secondary_constructor", "getter", "setter", "when_expression":
            scoped = true
            push(.local)
        default:
            scoped = false
        }
        var addedReceiver = false
        defer {
            if addedReceiver { receivers.removeLast() }
            if scoped { pop() }
        }

        switch kind {
        case "function_declaration", "getter", "setter":
            if kind == "function_declaration" {
                if node.firstNamedChild(ofType: "receiver_type") != nil {
                    receivers.append(scopes.count - 1)
                    addedReceiver = true
                }
            } else {
                declare("field", Self.suppressed)
                if accessorHasReceiver {
                    receivers.append(scopes.count - 1)
                    addedReceiver = true
                }
            }
            // Constructor parameters are not visible in members or accessors.
            let savedConstructor = constructorBindings
            constructorBindings = nil
            for child in node.namedChildren { walk(child, depth: depth + 1) }
            constructorBindings = savedConstructor
            return
        case "lambda_literal":
            if node.firstNamedChild(ofType: "lambda_parameters") == nil {
                declare("it", "variable.builtin")
            }
            if !lambdaHasNoReceiver(node) {
                receivers.append(scopes.count - 1)
                addedReceiver = true
            }
        case "anonymous_initializer" where classScope == scopes.count - 1:
            withConstructorScope {
                for child in node.namedChildren { walk(child, depth: depth + 1) }
            }
            return
        case "for_statement", "when_subject":
            // The iterable or subject cannot see the variables it declares.
            var declarations: [SyntaxNode] = []
            var bodies: [SyntaxNode] = []
            for child in node.namedChildren {
                switch child.type {
                case "variable_declaration", "multi_variable_declaration": declarations.append(child)
                case "control_structure_body": bodies.append(child)
                default: walk(child, depth: depth + 1)
                }
            }
            for declaration in declarations { declareVariables(declaration, role: "variable.local") }
            for body in bodies { walk(body, depth: depth + 1) }
            return
        case "class_parameter", "property_declaration":
            walkProperty(node, depth: depth)
            return
        case "parameter", "parameter_with_optional_type", "variable_declaration", "catch_block":
            if let id = identifier(node), id.text != "_" {
                let parent = node.parent
                let inLambda = parent?.type == "lambda_parameters"
                    || (parent?.type == "multi_variable_declaration" && parent?.parent?.type == "lambda_parameters")
                let role = kind == "variable_declaration" && !inLambda ? "variable.local" : "variable.parameter"
                declare(id.text, role)
                emit(id, role)
            }
            if kind != "catch_block" { return }
            for child in node.namedChildren where child.type == "statements" { walk(child, depth: depth + 1) }
            return
        case "simple_identifier":
            resolve(node)
            return
        case "import_list", "package_header", "annotation", "user_type", "type_parameters", "modifiers",
             "object_literal", "anonymous_function", "receiver_type":
            return
        default:
            break
        }
        for child in node.namedChildren { walk(child, depth: depth + 1) }
    }

    private func walkProperty(_ node: SyntaxNode, depth: Int) {
        let member = classScope == scopes.count - 1
        accessorHasReceiver = node.firstNamedChild(ofType: "receiver_type") != nil
        if let multi = node.firstNamedChild(ofType: "multi_variable_declaration") {
            let role = bindingKind(node) == "var" ? "variable.local.mutable" : "variable.local"
            for child in node.namedChildren where child.byteRange != multi.byteRange {
                walk(child, depth: depth + 1)
            }
            declareVariables(multi, role: role)
            return
        }
        let base = scopes.count == 1 ? "variable.package" : (member ? "property.instance" : "variable.local")
        let resolved = binding(node, base: base)
        if let (id, role) = resolved { emit(id, role) }
        // A new local is invisible in its own initializer.
        let skipped = resolved?.0.byteRange
        let initializer = {
            for child in node.namedChildren where child.type != "variable_declaration" && child.byteRange != skipped {
                self.walk(child, depth: depth + 1)
            }
        }
        if member { withConstructorScope(initializer) } else { initializer() }
        if let (id, role) = resolved { declare(id.text, role) }
    }

    private func resolve(_ node: SyntaxNode) {
        guard let parent = node.parent else { return }
        if parent.type == "navigation_suffix" {
            if let classScope, !hasReceiver(above: classScope), let receiver = parent.parent,
               receiver.namedChild(at: 0)?.type == "this_expression",
               receiver.namedChild(at: 1)?.byteRange == parent.byteRange,
               let role = scopes[classScope][node.text], !role.isEmpty { emit(node, role) }
            return
        }
        if parent.type == "value_argument", parent.namedChild(at: 0)?.byteRange == node.byteRange,
           parent.children.contains(where: { $0.type == "=" }) { return }
        if parent.type == "call_expression", parent.namedChild(at: 0)?.byteRange == node.byteRange { return }
        if parent.type == "function_declaration" || parent.type == "identifier" || parent.type == "enum_entry" { return }
        if let role = lookup(node.text) { emit(node, role) }
    }
}
