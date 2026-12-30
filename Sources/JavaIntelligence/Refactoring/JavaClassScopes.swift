import Foundation

/// A class body in a source file: the classes it is or inherits from, and what it declares itself.
struct JavaClassScope {
    let body: SyntaxNode
    /// The class itself, when it has a name, and every supertype.
    let types: Set<String>
    let methodNames: Set<String>
    let fieldNames: Set<String>
}

/// The class bodies of one source file, for working out what a simple name finds from a given place.
struct JavaClassScopes {
    let tree: JavaSyntaxTree
    let url: URL
    let index: JavaIndex
    private let fileStubs: JavaSourceFileStubs

    var packageName: String { fileStubs.packageName }

    init(tree: JavaSyntaxTree, url: URL, index: JavaIndex) {
        self.tree = tree
        self.url = url
        self.index = index
        fileStubs = JavaSourceStubBuilder.build(tree: tree, url: url)
    }

    private static let typeDeclarations: Set<String> = [
        "class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"
    ]
    private static let bodyTypes: Set<String> = ["class_body", "interface_body", "enum_body", "annotation_type_body"]

    /// The class bodies around `node`, innermost first.
    func enclosing(_ node: SyntaxNode) async -> [JavaClassScope] {
        var result: [JavaClassScope] = []
        var current = node.parent
        while let candidate = current {
            if Self.bodyTypes.contains(candidate.type) {
                result.append(await scope(of: candidate))
            }
            current = candidate.parent
        }
        return result
    }

    /// The body of the named class `qualifiedName` in this file.
    func body(of qualifiedName: String) -> SyntaxNode? {
        var found: SyntaxNode?
        tree.rootNode.forEachDescendant { node in
            if found == nil, Self.typeDeclarations.contains(node.type), self.qualifiedName(of: node) == qualifiedName {
                found = node.child(byFieldName: "body")
            }
        }
        return found
    }

    func scope(of body: SyntaxNode) async -> JavaClassScope {
        var methodNames: Set<String> = []
        var fieldNames: Set<String> = []
        for member in Self.members(of: body) {
            switch member.type {
            case "method_declaration":
                if let name = member.child(byFieldName: "name")?.text {
                    methodNames.insert(name)
                }
            case "field_declaration", "constant_declaration":
                fieldNames.formUnion(member.namedChildren(ofType: "variable_declarator").compactMap { $0.child(byFieldName: "name")?.text })
            case "enum_constant":
                if let name = member.child(byFieldName: "name")?.text {
                    fieldNames.insert(name)
                }
            default:
                break
            }
        }
        return JavaClassScope(body: body, types: await types(of: body), methodNames: methodNames, fieldNames: fieldNames)
    }

    /// Whether a simple field name in `scope` finds a field of the class or one it inherits.
    func hasField(_ name: String, in scope: JavaClassScope) async -> Bool {
        if scope.fieldNames.contains(name) {
            return true
        }
        for type in scope.types where await inherits(field: name, from: type) {
            return true
        }
        return false
    }

    /// Whether a simple method name in `scope` finds a method of the class or one it inherits.
    func hasMethod(_ name: String, in scope: JavaClassScope) async -> Bool {
        if scope.methodNames.contains(name) {
            return true
        }
        for type in scope.types where await inherits(method: name, from: type) {
            return true
        }
        return false
    }

    private func inherits(field name: String, from type: String) async -> Bool {
        let stub = await index.classStub(qualifiedName: type)
        return stub?.fields.contains { field in field.name == name && !field.modifiers.contains(.privateFlag) } ?? false
    }

    private func inherits(method name: String, from type: String) async -> Bool {
        let stub = await index.classStub(qualifiedName: type)
        return stub?.methods.contains { method in
            !method.isConstructor && method.name == name && !method.modifiers.contains(.privateFlag)
        } ?? false
    }

    /// The simple name of the class `body` belongs to; nil for an anonymous class or enum constant.
    static func name(of body: SyntaxNode) -> String? {
        guard let owner = body.parent, typeDeclarations.contains(owner.type) else {
            return nil
        }
        return owner.child(byFieldName: "name")?.text
    }

    private static func members(of body: SyntaxNode) -> [SyntaxNode] {
        var members = body.namedChildren
        if body.type == "enum_body", let declarations = body.firstNamedChild(ofType: "enum_body_declarations") {
            members += declarations.namedChildren
        }
        return members
    }

    private func qualifiedName(of declaration: SyntaxNode) -> String? {
        var names: [String] = []
        var current: SyntaxNode? = declaration
        while let node = current {
            if Self.typeDeclarations.contains(node.type), let name = node.child(byFieldName: "name")?.text {
                names.insert(name, at: 0)
            }
            current = node.parent
        }
        guard !names.isEmpty else {
            return nil
        }
        let package = fileStubs.packageName
        return ((package.isEmpty ? [] : [package]) + names).joined(separator: ".")
    }

    /// The class a body belongs to, with its supertypes.
    private func types(of body: SyntaxNode) async -> Set<String> {
        guard let owner = body.parent else {
            return []
        }
        if Self.typeDeclarations.contains(owner.type), let name = qualifiedName(of: owner),
           await index.classStub(qualifiedName: name) != nil {
            return await JavaMemberLookup.supertypeClosure(of: name, index: index)
        }
        var written: [SyntaxNode] = []
        switch owner.type {
        case "object_creation_expression":
            written = [owner.child(byFieldName: "type")].compactMap { $0 }
        case "enum_constant":
            // The enum the constant belongs to.
            var current = owner.parent
            while let node = current, node.type != "enum_declaration" {
                current = node.parent
            }
            guard let declaration = current, let name = qualifiedName(of: declaration) else {
                return []
            }
            return await JavaMemberLookup.supertypeClosure(of: name, index: index)
        default:
            // A local class: what it says it extends and implements.
            written = [owner.child(byFieldName: "superclass"), owner.child(byFieldName: "interfaces")]
                .compactMap { $0 }
                .flatMap(Self.typeNodes)
        }
        var result: Set<String> = []
        for node in written {
            let context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: node.startByte)
            let type = await JavaTypeResolver.resolve(JavaTypeNodeConverter.convert(node), context: context, index: index)
            if let name = type.erasedQualifiedName {
                result.formUnion(await JavaMemberLookup.supertypeClosure(of: name, index: index))
            }
        }
        return result
    }

    private static func typeNodes(in clause: SyntaxNode) -> [SyntaxNode] {
        clause.namedChildren.flatMap { child in
            child.type == "type_list" ? child.namedChildren : [child]
        }
    }
}
