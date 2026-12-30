import Foundation

/// One pass over a Java syntax tree that classifies identifiers with a scope chain. See
/// ``JavaSemanticTokenProvider`` for what it does and does not resolve.
final class JavaSemanticWalker {
    private enum Binding {
        /// A local or parameter carries the byte range of its declaring name.
        case local(Range<Int>)
        case parameter(Range<Int>)
        case field(isStatic: Bool, isFinal: Bool)
        case enumConstant
        case typeParameter
    }

    private struct Pending {
        var token: JavaSemanticToken
        /// A type name the file does not declare; its kind comes from the index.
        var externalName: String?
    }

    /// Receives every declaration and use of a local or parameter as `(declaration name range,
    /// identifier range, isDeclaration)`. Set by ``JavaLocalUsages``; nil for token output.
    var localSink: ((Range<Int>, Range<Int>, Bool) -> Void)?

    private let tree: JavaSyntaxTree
    var syntaxTree: JavaSyntaxTree { tree }
    private let importList: JavaImportList
    private var utf16Offsets: [Int32]?
    private var scopes: [[String: Binding]] = []
    private var pending: [Pending] = []
    private var declaredTypes: [String: JavaSemanticTokenKind] = [:]
    private var enumEntries: [String: Set<String>] = [:]
    private var staticMethodNames: Set<String> = []
    private var staticImportedMembers: Set<String> = []
    private var visited = 0

    private static let typeDeclarations: [String: JavaSemanticTokenKind] = [
        "class_declaration": .classType, "interface_declaration": .interfaceType, "enum_declaration": .enumType,
        "record_declaration": .recordType, "annotation_type_declaration": .annotationType
    ]

    init(tree: JavaSyntaxTree, source: String) {
        self.tree = tree
        self.importList = JavaImportList(tree: tree)
        if source.utf8.count != source.utf16.count {
            var table = [Int32](repeating: 0, count: tree.sourceBytes.count + 1)
            var units: Int32 = 0
            for (index, byte) in tree.sourceBytes.enumerated() {
                table[index] = units
                // Continuation bytes add nothing; a 4-byte sequence is two UTF-16 units.
                if byte & 0xC0 != 0x80 { units += byte >= 0xF0 ? 2 : 1 }
            }
            table[tree.sourceBytes.count] = units
            utf16Offsets = table
        }
    }

    /// Type names used but not declared in the file.
    var undeclaredTypeNames: Set<String> {
        Set(pending.compactMap(\.externalName))
    }

    /// Where a simple type name may live: an import naming it, its own package, then `java.lang`.
    func candidateQualifiedNames(for name: String) -> [String] {
        var result = importList.entries
            .filter { !$0.isStatic && !$0.isOnDemand && $0.qualifiedName.hasSuffix("." + name) }
            .map(\.qualifiedName)
        result += importList.entries.filter { !$0.isStatic && $0.isOnDemand }.map { "\($0.qualifiedName).\(name)" }
        result.append(importList.packageName.isEmpty ? name : "\(importList.packageName).\(name)")
        result.append("java.lang.\(name)")
        return result
    }

    /// Runs the iterative pass. `false` when the task was cancelled part way.
    func run() -> Bool {
        let root = tree.rootNode
        collectDeclarations(root)
        for entry in importList.entries where entry.isStatic && !entry.isOnDemand {
            if let last = entry.qualifiedName.split(separator: ".").last { staticImportedMembers.insert(String(last)) }
        }
        scopes = [[:]]
        return walk(root)
    }

    func finish(externalKinds: [String: JavaTypeKind]) -> [JavaSemanticToken] {
        var tokens = pending.map { entry -> JavaSemanticToken in
            guard let name = entry.externalName, let kind = externalKinds[name] else { return entry.token }
            let mapped: JavaSemanticTokenKind
            switch kind {
            case .classKind: mapped = .classType
            case .interfaceKind: mapped = .interfaceType
            case .enumKind: mapped = .enumType
            case .recordKind: mapped = .recordType
            case .annotationKind: mapped = .annotationType
            }
            return JavaSemanticToken(range: entry.token.range, kind: mapped, isDeclaration: entry.token.isDeclaration)
        }
        tokens.sort { $0.range.lowerBound < $1.range.lowerBound }
        return tokens
    }

    // MARK: - Declarations

    private func collectDeclarations(_ root: SyntaxNode) {
        var stack = [root]
        while let node = stack.popLast() {
            if let kind = Self.typeDeclarations[node.type], let name = node.child(byFieldName: "name") {
                // A simple qualifier cannot distinguish nested types sharing the same name.
                if kind == .enumType, declaredTypes[name.text] == nil, let body = node.child(byFieldName: "body") {
                    enumEntries[name.text] = Set(body.namedChildren.compactMap {
                        $0.type == "enum_constant" ? $0.child(byFieldName: "name")?.text : nil
                    })
                } else {
                    enumEntries[name.text] = nil
                }
                declaredTypes[name.text] = kind
            }
            if node.type == "method_declaration", let name = node.child(byFieldName: "name"),
               node.hasModifier("static") {
                staticMethodNames.insert(name.text)
            }
            stack.append(contentsOf: node.children)
        }
    }

    // MARK: - Walk

    private enum WalkStep {
        case visit(SyntaxNode)
        case leaveScope
        case declare(SyntaxNode, Binding, JavaSemanticTokenKind)
        case emitField(SyntaxNode, isStatic: Bool, isFinal: Bool)
    }

    private func walk(_ root: SyntaxNode) -> Bool {
        var stack: [WalkStep] = [.visit(root)]
        while let step = stack.popLast() {
            switch step {
            case .leaveScope:
                scopes.removeLast()
            case .declare(let node, let binding, let kind):
                bindLocal(node, binding)
                emit(node, kind, isDeclaration: true)
            case .emitField(let node, let isStatic, let isFinal):
                emit(node, .field, isStatic: isStatic, isFinal: isFinal)
            case .visit(let node):
                visited += 1
                if visited % 512 == 0, Task.isCancelled { return false }
                visit(node, steps: &stack)
            }
        }
        return true
    }

    private func visit(_ node: SyntaxNode, steps: inout [WalkStep]) {
        switch node.type {
        case "class_declaration", "interface_declaration", "enum_declaration", "record_declaration",
             "annotation_type_declaration":
            visitTypeDeclaration(node, steps: &steps)
        case "method_declaration", "constructor_declaration", "compact_constructor_declaration":
            visitMethod(node, steps: &steps)
        case "lambda_expression":
            scopes.append([:])
            steps.append(.leaveScope)
            var children = node.children.filter(\.isNamed)
            if localSink != nil, let single = node.child(byFieldName: "parameters"), single.type == "identifier" {
                bindLocal(single, .parameter(single.byteRange))
                children.removeAll { $0.byteRange == single.byteRange }
            }
            appendVisits(children, to: &steps)
        case "block", "constructor_body", "switch_block", "for_statement", "enhanced_for_statement", "catch_clause",
             "try_with_resources_statement":
            scopes.append([:])
            steps.append(.leaveScope)
            appendVisits(node.children.filter(\.isNamed), to: &steps)
        case "local_variable_declaration":
            visitLocalDeclaration(node, steps: &steps)
        case "field_declaration":
            visitFieldDeclaration(node, steps: &steps)
        case "formal_parameter", "spread_parameter", "catch_formal_parameter", "inferred_parameters", "resource",
             "type_pattern", "record_pattern", "record_pattern_component":
            visitParameter(node, steps: &steps)
        case "instanceof_expression":
            let name = node.child(byFieldName: "name")
            if let name { steps.append(.declare(name, .local(name.byteRange), .localVariable)) }
            appendVisits(node.children.filter { $0.isNamed && $0.byteRange != name?.byteRange }, to: &steps)
        case "method_invocation":
            visitInvocation(node, steps: &steps)
        case "object_creation_expression":
            visitCreation(node, steps: &steps)
        case "field_access":
            visitFieldAccess(node, steps: &steps)
        case "element_value_pair":
            if let value = node.child(byFieldName: "value") { steps.append(.visit(value)) }
        case "marker_annotation", "annotation":
            visitAnnotation(node, steps: &steps)
        case "type_identifier":
            classify(typeName: node)
        case "identifier":
            classify(expressionName: node)
        default:
            appendVisits(node.children.filter(\.isNamed), to: &steps)
        }
    }

    private func visitTypeDeclaration(_ node: SyntaxNode, steps: inout [WalkStep]) {
        guard let kind = Self.typeDeclarations[node.type], let name = node.child(byFieldName: "name") else {
            appendVisits(node.children.filter(\.isNamed), to: &steps)
            return
        }
        emit(name, kind, isDeclaration: true)
        scopes.append([:])
        steps.append(.leaveScope)
        var headerNodes: [SyntaxNode] = []
        if let parameters = node.child(byFieldName: "type_parameters") {
            for parameter in parameters.namedChildren(ofType: "type_parameter") {
                if let id = parameter.namedChild(at: 0) {
                    bind(id.text, .typeParameter)
                    emit(id, .typeParameter, isDeclaration: true)
                }
                headerNodes.append(contentsOf: parameter.namedChildren.dropFirst())
            }
        }
        if node.type == "record_declaration", let components = node.child(byFieldName: "parameters") {
            for component in components.namedChildren(ofType: "formal_parameter") {
                if let id = component.child(byFieldName: "name") {
                    bind(id.text, .field(isStatic: false, isFinal: true))
                    emit(id, .field, isFinal: true, isDeclaration: true)
                }
                if let type = component.child(byFieldName: "type") { headerNodes.append(type) }
            }
        }
        let body = node.child(byFieldName: "body")
        if let body { bindMembers(of: body) }
        var children = headerNodes
        for child in node.children where child.isNamed {
            let isBody = body.map { $0.byteRange == child.byteRange } ?? false
            let isName = child.byteRange == name.byteRange
            let isHeader = child.type == "type_parameters"
                || (node.type == "record_declaration" && child.type == "formal_parameters")
            if isBody || (!isName && !isHeader && child.type != "modifiers") || child.type == "modifiers" {
                children.append(child)
            }
        }
        appendVisits(children, to: &steps)
    }

    /// Fields and enum constants are visible throughout a type body, whatever their order.
    private func bindMembers(of body: SyntaxNode) {
        var stack = [body]
        while let container = stack.popLast() {
            for member in container.namedChildren {
                switch member.type {
                case "field_declaration":
                    let modifiers = member.children.first { $0.type == "modifiers" }?.text ?? ""
                    let parentType = body.parent?.type
                    let isInterface = parentType == "interface_declaration" || parentType == "annotation_type_declaration"
                    let isStatic = modifiers.contains("static") || isInterface
                    let isFinal = modifiers.contains("final") || isInterface
                    for declarator in member.namedChildren(ofType: "variable_declarator") {
                        if let id = declarator.child(byFieldName: "name") {
                            bind(id.text, .field(isStatic: isStatic, isFinal: isFinal))
                        }
                    }
                case "enum_constant":
                    if let id = member.child(byFieldName: "name") { bind(id.text, .enumConstant) }
                case "enum_body_declarations":
                    stack.append(member)
                default:
                    break
                }
            }
        }
        for constant in body.namedChildren(ofType: "enum_constant") {
            if let id = constant.child(byFieldName: "name") { bind(id.text, .enumConstant) }
        }
    }

    private func visitMethod(_ node: SyntaxNode, steps: inout [WalkStep]) {
        scopes.append([:])
        steps.append(.leaveScope)
        let isConstructor = node.type != "method_declaration"
        if let name = node.child(byFieldName: "name") {
            emit(name, isConstructor ? .constructor : .methodDeclaration, isStatic: isStatic(node), isDeclaration: true)
        }
        if let parameters = node.child(byFieldName: "type_parameters") {
            for parameter in parameters.namedChildren(ofType: "type_parameter") {
                if let id = parameter.namedChild(at: 0) {
                    bind(id.text, .typeParameter)
                    emit(id, .typeParameter, isDeclaration: true)
                }
            }
        }
        let name = node.child(byFieldName: "name")
        appendVisits(node.children.filter {
            $0.isNamed && $0.byteRange != name?.byteRange && $0.type != "type_parameters"
        }, to: &steps)
    }

    private func isStatic(_ node: SyntaxNode) -> Bool {
        node.hasModifier("static")
    }

    private func visitLocalDeclaration(_ node: SyntaxNode, steps: inout [WalkStep]) {
        var ordered: [WalkStep] = []
        for child in node.children where child.isNamed {
            if child.type == "variable_declarator", let id = child.child(byFieldName: "name") {
                ordered.append(.declare(id, .local(id.byteRange), .localVariable))
                ordered += child.namedChildren.filter { $0.byteRange != id.byteRange }.map(WalkStep.visit)
            } else {
                ordered.append(.visit(child))
            }
        }
        steps.append(contentsOf: ordered.reversed())
    }

    private func visitFieldDeclaration(_ node: SyntaxNode, steps: inout [WalkStep]) {
        var children: [SyntaxNode] = []
        for child in node.children where child.isNamed {
            guard child.type == "variable_declarator", let id = child.child(byFieldName: "name") else {
                children.append(child)
                continue
            }
            if case .field(let isStatic, let isFinal)? = lookup(id.text) {
                emit(id, .field, isStatic: isStatic, isFinal: isFinal, isDeclaration: true)
            }
            children += child.namedChildren.filter { $0.byteRange != id.byteRange }
        }
        appendVisits(children, to: &steps)
    }

    private func visitParameter(_ node: SyntaxNode, steps: inout [WalkStep]) {
        if node.type == "inferred_parameters" {
            for id in node.namedChildren(ofType: "identifier") {
                bindLocal(id, .parameter(id.byteRange))
                emit(id, .parameter, isDeclaration: true)
            }
            return
        }
        var name = node.child(byFieldName: "name")
            ?? node.namedChildren(ofType: "variable_declarator").first?.child(byFieldName: "name")
            ?? (node.type == "type_pattern" || node.type == "catch_formal_parameter"
                ? node.namedChildren(ofType: "identifier").last : nil)
        if node.type == "record_pattern_component", name == nil,
           node.firstNamedChild(ofType: "record_pattern") == nil {
            name = node.namedChildren(ofType: "identifier").last
        }
        let isLocal = node.type == "resource" || node.type == "type_pattern" || node.type == "record_pattern_component"
        if let name {
            bindLocal(name, isLocal ? .local(name.byteRange) : .parameter(name.byteRange))
            emit(name, isLocal ? .localVariable : .parameter, isDeclaration: true)
        }
        var children: [SyntaxNode] = []
        for child in node.namedChildren where child.byteRange != name?.byteRange {
            if child.type == "variable_declarator" {
                children += child.namedChildren.filter { $0.byteRange != name?.byteRange }
            } else {
                children.append(child)
            }
        }
        appendVisits(children, to: &steps)
    }

    private func visitInvocation(_ node: SyntaxNode, steps: inout [WalkStep]) {
        let name = node.child(byFieldName: "name")
        let object = node.child(byFieldName: "object")
        var isStaticCall = false
        if let object {
            if object.type == "identifier", lookup(object.text) == nil, isTypeLike(object.text) { isStaticCall = true }
        } else if let name {
            isStaticCall = staticMethodNames.contains(name.text) || staticImportedMembers.contains(name.text)
        }
        if let name { emit(name, .methodCall, isStatic: isStaticCall) }
        var children: [SyntaxNode] = []
        for child in node.children where child.isNamed {
            if child.byteRange == name?.byteRange { continue }
            if child.byteRange == object?.byteRange, isStaticCall, child.type == "identifier" {
                emitType(child)
            } else {
                children.append(child)
            }
        }
        appendVisits(children, to: &steps)
    }

    private func visitCreation(_ node: SyntaxNode, steps: inout [WalkStep]) {
        var children: [SyntaxNode] = []
        for child in node.children where child.isNamed {
            if child.byteRange == node.child(byFieldName: "type")?.byteRange, child.type == "type_identifier" {
                emitConstructorOrType(child)
            } else {
                children.append(child)
            }
        }
        appendVisits(children, to: &steps)
    }

    private func visitFieldAccess(_ node: SyntaxNode, steps: inout [WalkStep]) {
        let object = node.child(byFieldName: "object")
        let field = node.child(byFieldName: "field")
        var isStatic = false
        if let object, object.type == "identifier", lookup(object.text) == nil, isTypeLike(object.text) {
            isStatic = true
            emitType(object)
        } else if let object {
            if let field {
                let isFinal = field.text.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
                    && field.text.contains(where: \.isUppercase)
                steps.append(.emitField(field, isStatic: false, isFinal: isFinal))
            }
            steps.append(.visit(object))
            return
        }
        guard let field else { return }
        if isStatic, let object, enumEntries[object.text]?.contains(field.text) == true {
            emit(field, .enumConstant)
            return
        }
        let isFinal = field.text.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
            && field.text.contains(where: \.isUppercase)
        emit(field, .field, isStatic: isStatic, isFinal: isFinal)
    }

    private func visitAnnotation(_ node: SyntaxNode, steps: inout [WalkStep]) {
        let name = node.child(byFieldName: "name")
        var children: [SyntaxNode] = []
        for child in node.children where child.isNamed {
            if child.byteRange == name?.byteRange, child.type == "identifier" {
                emitType(child, forcedKind: .annotationType)
            } else {
                children.append(child)
            }
        }
        appendVisits(children, to: &steps)
    }

    private func appendVisits(_ nodes: [SyntaxNode], to steps: inout [WalkStep]) {
        steps.append(contentsOf: nodes.reversed().map(WalkStep.visit))
    }
    private func classify(typeName node: SyntaxNode) {
        let name = node.text
        if case .typeParameter? = lookup(name) {
            emit(node, .typeParameter)
        } else {
            emitType(node)
        }
    }

    private func classify(expressionName node: SyntaxNode) {
        let name = node.text
        if let binding = lookup(name) {
            switch binding {
            case .local(let declaration):
                localSink?(declaration, node.byteRange, false)
                emit(node, .localVariable)
            case .parameter(let declaration):
                localSink?(declaration, node.byteRange, false)
                emit(node, .parameter)
            case .field(let isStatic, let isFinal): emit(node, .field, isStatic: isStatic, isFinal: isFinal)
            case .enumConstant: emit(node, .enumConstant)
            case .typeParameter: emit(node, .typeParameter)
            }
        } else if declaredTypes[name] != nil {
            emitType(node)
        } else if staticImportedMembers.contains(name) {
            let isConstantName = name.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
            emit(node, .field, isStatic: true, isFinal: isConstantName)
        }
    }

    // MARK: - Emitting

    private func isTypeLike(_ name: String) -> Bool {
        declaredTypes[name] != nil || (name.first?.isUppercase ?? false)
    }

    /// Binds a local or parameter name and reports its declaration to ``localSink``.
    private func bindLocal(_ node: SyntaxNode, _ binding: Binding) {
        bind(node.text, binding)
        localSink?(node.byteRange, node.byteRange, true)
    }

    private func bind(_ name: String, _ binding: Binding) {
        guard !scopes.isEmpty else { return }
        scopes[scopes.count - 1][name] = binding
    }

    private func lookup(_ name: String) -> Binding? {
        for scope in scopes.reversed() {
            if let binding = scope[name] { return binding }
        }
        return nil
    }

    private func emitConstructorOrType(_ node: SyntaxNode) {
        // A constructor call is coloured as the type it creates, as editors usually do; the
        // dedicated `constructor` kind is for the declaration.
        emitType(node)
    }

    private func emitType(_ node: SyntaxNode, forcedKind: JavaSemanticTokenKind? = nil) {
        let name = node.text
        if let forcedKind {
            emit(node, forcedKind)
        } else if let kind = declaredTypes[name] {
            emit(node, kind)
        } else {
            append(JavaSemanticToken(range: utf16Range(of: node), kind: .classType), externalName: name)
        }
    }

    private func emit(_ node: SyntaxNode, _ kind: JavaSemanticTokenKind, isStatic: Bool = false, isFinal: Bool = false, isDeclaration: Bool = false) {
        append(JavaSemanticToken(range: utf16Range(of: node), kind: kind, isStatic: isStatic, isFinal: isFinal, isDeclaration: isDeclaration), externalName: nil)
    }

    private func append(_ token: JavaSemanticToken, externalName: String?) {
        guard token.range.upperBound > token.range.lowerBound else { return }
        pending.append(Pending(token: token, externalName: externalName))
    }

    private func utf16Range(of node: SyntaxNode) -> Range<Int> {
        guard let table = utf16Offsets else { return node.startByte..<node.endByte }
        return Int(table[node.startByte])..<Int(table[node.endByte])
    }
}
