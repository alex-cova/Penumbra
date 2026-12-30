import Foundation

/// Why deleting a declaration that nothing names would still change the program, or nil. Frameworks,
/// serialization and launchers reach some declarations without naming them, overrides are reached through the
/// types above, and initializers run whether or not the field is read.
struct JavaSafeDeleteCheck {
    let index: JavaIndex
    let tree: JavaSyntaxTree
    let fileStubs: JavaSourceFileStubs

    private static let harmlessAnnotations: Set<String> = [
        "Deprecated", "SuppressWarnings", "SafeVarargs", "FunctionalInterface", "Override",
        "Nullable", "NonNull", "NotNull", "CheckReturnValue"
    ]
    private static let serializationMembers: Set<String> = [
        "readObject", "writeObject", "readObjectNoData", "readResolve", "writeReplace",
        "serialVersionUID", "serialPersistentFields"
    ]
    /// Constructors that only build a value, so dropping a field initialized with one changes nothing.
    private static let effectFreeConstructors: Set<String> = [
        "java.lang.Object", "java.lang.StringBuilder", "java.util.ArrayList", "java.util.LinkedList",
        "java.util.ArrayDeque", "java.util.HashMap", "java.util.LinkedHashMap", "java.util.TreeMap",
        "java.util.HashSet", "java.util.LinkedHashSet", "java.util.TreeSet"
    ]

    /// `declaration` is the type or member declaration about to go; `name` is its name.
    func reason(toKeep declaration: SyntaxNode, name: String, symbolID: JavaSymbolID) async -> String? {
        if let annotation = frameworkAnnotation(on: declaration) {
            return "\(name) is annotated with @\(annotation), so a framework may use it without naming it."
        }
        switch symbolID {
        case .method(let declaringClass, _, _):
            return await reasonToKeepMethod(declaration, name: name, declaringClass: declaringClass, symbolID: symbolID)
        case .field:
            return await reasonToKeepField(declaration, name: name)
        case .constructor:
            let body = declaration.parent
            let constructors = body?.namedChildren.filter { $0.type == "constructor_declaration" } ?? []
            let isPrivate = declaration.firstNamedChild(ofType: "modifiers")?.text.contains("private") == true
            return constructors.count == 1 && isPrivate
                ? "Deleting the only, private constructor would let other code create instances."
                : nil
        default:
            return nil
        }
    }

    private func reasonToKeepMethod(
        _ declaration: SyntaxNode, name: String, declaringClass: String, symbolID: JavaSymbolID
    ) async -> String? {
        let parameters = declaration.child(byFieldName: "parameters")?.namedChildren.filter { !$0.isExtra } ?? []
        let isStatic = declaration.firstNamedChild(ofType: "modifiers")?.text.contains("static") == true
        if name == "main", isStatic {
            return "main is a program's entry point."
        }
        if Self.serializationMembers.contains(name) {
            return "Java serialization calls \(name) without naming it."
        }
        let objectMethods = ["toString": 0, "hashCode": 0, "equals": 1, "clone": 0, "finalize": 0]
        if !isStatic, objectMethods[name] == parameters.count {
            return "\(name) overrides java.lang.Object, so code calls it without naming this class."
        }
        if declaration.firstNamedChild(ofType: "modifiers")?.text.contains("@Override") == true {
            return "\(name) overrides a method of a supertype; calls through that type would change."
        }
        if let other = await JavaMethodFamily.members(of: symbolID, index: index).first(where: { $0.declaringClass != declaringClass }) {
            return "\(name) and \(other.declaringClass).\(other.method.name) override one another; calls would change."
        }
        if !isStatic, let missing = await unindexedSupertype(of: declaringClass) {
            return "\(missing) isn't indexed, so it can't be checked whether \(name) overrides one of its methods."
        }
        return nil
    }

    private func reasonToKeepField(_ declaration: SyntaxNode, name: String) async -> String? {
        if Self.serializationMembers.contains(name) {
            return "Java serialization reads \(name) without naming it."
        }
        var owner = declaration.parent
        while let node = owner, !node.type.hasSuffix("_declaration") { owner = node.parent }
        if let owner, let annotation = frameworkAnnotation(on: owner) {
            return "The class is annotated with @\(annotation), so a framework may use its fields without naming them."
        }
        let declarators = declaration.namedChildren(ofType: "variable_declarator")
        guard let value = declarators.first(where: { $0.child(byFieldName: "name")?.text == name })?.child(byFieldName: "value")
        else { return nil }
        let context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: value.startByte)
        let constant = JavaConstantExpression(context: context, fileStubs: fileStubs, index: index, locals: [])
        if await isEffectFree(value, constant: constant, context: context) {
            return nil
        }
        return "The initializer of \(name) does something when the object is created, which deleting it would stop."
    }

    private func isEffectFree(_ node: SyntaxNode, constant: JavaConstantExpression, context: JavaResolutionContext) async -> Bool {
        if await constant.isConstant(node) {
            return true
        }
        let parts: [SyntaxNode]
        switch node.type {
        case "identifier", "this", "lambda_expression", "method_reference":
            return true
        case "field_access":
            return node.child(byFieldName: "object")?.type == "this"
        case "parenthesized_expression", "unary_expression", "binary_expression", "ternary_expression",
             "array_initializer", "dimensions_expr":
            parts = node.namedChildren
        case "cast_expression":
            parts = node.child(byFieldName: "value").map { [$0] } ?? []
        case "array_creation_expression":
            parts = node.namedChildren.filter { $0.type == "dimensions_expr" || $0.type == "array_initializer" }
        case "object_creation_expression":
            return await isEffectFreeCreation(node, constant: constant, context: context)
        default:
            return false
        }
        for part in parts where !part.isExtra {
            guard await isEffectFree(part, constant: constant, context: context) else {
                return false
            }
        }
        return true
    }

    private func isEffectFreeCreation(
        _ node: SyntaxNode, constant: JavaConstantExpression, context: JavaResolutionContext
    ) async -> Bool {
        guard let type = node.child(byFieldName: "type"), node.namedChildren(ofType: "class_body").isEmpty,
              let arguments = node.child(byFieldName: "arguments") else {
            return false
        }
        let written = String(type.text.prefix { $0 != "<" })
        var qualified = written
        let resolved = await JavaTypeResolver.resolve(.unresolved(simpleName: written, arguments: []), context: context, index: index)
        if case .classType(let name, _, _) = resolved {
            qualified = name
        }
        guard Self.effectFreeConstructors.contains(qualified) else {
            return false
        }
        for argument in arguments.namedChildren where !argument.isExtra {
            guard await constant.isConstant(argument) else {
                return false
            }
        }
        return true
    }

    private func frameworkAnnotation(on declaration: SyntaxNode) -> String? {
        guard let modifiers = declaration.firstNamedChild(ofType: "modifiers") else {
            return nil
        }
        for child in modifiers.namedChildren where child.type == "annotation" || child.type == "marker_annotation" {
            guard let written = child.child(byFieldName: "name")?.text else { continue }
            let simple = String(written.split(separator: ".").last ?? "")
            if !Self.harmlessAnnotations.contains(simple) {
                return simple
            }
        }
        return nil
    }

    /// A supertype of `type` the index knows nothing about.
    private func unindexedSupertype(of type: String) async -> String? {
        var pending = [type]
        var seen: Set<String> = [type, "java.lang.Object", "java.lang.Record", "java.lang.Enum"]
        while let current = pending.popLast() {
            for name in await JavaMemberLookup.directSupertypeNames(of: current, index: index) where seen.insert(name).inserted {
                if await index.classStub(qualifiedName: name) == nil {
                    return name
                }
                pending.append(name)
            }
        }
        return nil
    }
}
