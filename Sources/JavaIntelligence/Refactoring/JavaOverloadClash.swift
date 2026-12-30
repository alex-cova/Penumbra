import Foundation

/// Whether two methods of one name could compete for the same call, so that changing one changes which one runs.
enum JavaOverloadClash {
    /// A method's parameter types, as far as they can be resolved.
    struct Signature {
        let types: [JavaTypeRef]
        let isVarargs: Bool

        var keys: [String] { types.map(JavaTypeKeys.parameterKey) }

        /// The types a call with `count` arguments would be checked against, or nil when it can't take that many.
        fileprivate func expanded(to count: Int) -> [JavaTypeRef]? {
            if types.count == count {
                return types
            }
            guard isVarargs, let last = types.last, case .array(let element) = last, count >= types.count - 1 else {
                return nil
            }
            return types.dropLast() + Array(repeating: element, count: count - types.count + 1)
        }
    }

    /// Whether some call could be passed to either one.
    static func competes(_ first: Signature, _ second: Signature, index: JavaIndex) async -> Bool {
        // Varargs take any number of arguments; one past the longer list covers them.
        for count in 0...(max(first.types.count, second.types.count) + 1) {
            guard let one = first.expanded(to: count), let other = second.expanded(to: count) else {
                continue
            }
            if await related(one, other, index: index) {
                return true
            }
        }
        return false
    }

    /// The parameter types of `method`, resolved with the imports of the file that declares it.
    static func signature(
        of method: JavaMethodStub, declaredOn stub: JavaClassStub, environment: JavaReferenceEnvironment
    ) async -> Signature {
        let types = await resolve(method.parameters.map(\.type), declaredOn: stub, environment: environment)
        let variables = Set((stub.typeParameters + method.typeParameters).map(\.name))
        return Signature(types: types.map { marked($0, variables: variables) }, isVarargs: method.modifiers.contains(.varargs))
    }

    /// The parameter types written as `texts` (`String`, `int...`) in the file that declares `stub`.
    static func signature(
        written texts: [String], declaredOn stub: JavaClassStub, environment: JavaReferenceEnvironment
    ) async -> Signature {
        var isVarargs = false
        let types: [JavaTypeRef] = texts.map { text in
            var written = text.trimmingCharacters(in: .whitespaces)
            let spread = written.hasSuffix("...")
            if spread {
                written.removeLast(3)
                isVarargs = true
            }
            let tree = JavaSyntaxParser().parse("class __T__ { \(written) __f__; }")
            var node: SyntaxNode?
            tree?.rootNode.forEachDescendant { candidate in
                if node == nil, candidate.type == "field_declaration" {
                    node = candidate.child(byFieldName: "type")
                }
            }
            let type = node.map(JavaTypeNodeConverter.convert) ?? .unresolved(simpleName: written, arguments: [])
            return spread ? .array(element: type) : type
        }
        let resolved = await resolve(types, declaredOn: stub, environment: environment)
        let variables = Set(stub.typeParameters.map(\.name))
        return Signature(types: resolved.map { marked($0, variables: variables) }, isVarargs: isVarargs)
    }

    /// Source types name type variables like classes; marking them lets them accept anything.
    private static func marked(_ type: JavaTypeRef, variables: Set<String>) -> JavaTypeRef {
        switch type {
        case .unresolved(let name, _) where variables.contains(name):
            return .typeVariable(name: name)
        case .array(let element):
            return .array(element: marked(element, variables: variables))
        default:
            return type
        }
    }

    private static func resolve(
        _ types: [JavaTypeRef], declaredOn stub: JavaClassStub, environment: JavaReferenceEnvironment
    ) async -> [JavaTypeRef] {
        var context = JavaResolutionContext(packageName: stub.packageName, imports: [])
        if case .source(let file, _) = stub.origin, let text = await environment.text(of: file),
           let tree = JavaSyntaxParser().parse(text) {
            let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: file)
            context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: 0)
        }
        var resolved: [JavaTypeRef] = []
        for type in types {
            resolved.append(await JavaTypeResolver.resolve(type, context: context, index: environment.index))
        }
        return resolved
    }

    private static func related(_ first: [JavaTypeRef], _ second: [JavaTypeRef], index: JavaIndex) async -> Bool {
        for (one, other) in zip(first, second) where await !related(one, other, index: index) {
            return false
        }
        return true
    }

    private static func related(_ first: JavaTypeRef, _ second: JavaTypeRef, index: JavaIndex) async -> Bool {
        if first == second {
            return true
        }
        switch (first, second) {
        case let (.primitive(one), .primitive(other)):
            return (one == .boolean) == (other == .boolean)
        case let (.primitive(primitive), .classType(name, _, _)), let (.classType(name, _, _), .primitive(primitive)):
            return accepts(name, boxed: primitive)
        case let (.array(one), .array(other)):
            return await related(one, other, index: index)
        case let (.classType(one, _, _), .classType(other, _, _)):
            return await relatedClasses(one, other, index: index)
        case let (.primitive(primitive), .unresolved(name, _)), let (.unresolved(name, _), .primitive(primitive)):
            // Only `Object`, the box and the box's supertypes take a primitive, resolved or not.
            return accepts("java.lang.\(name.split(separator: ".").last ?? "")", boxed: primitive)
        default:
            // Type variables, unresolved names and wildcards: assume they can.
            return true
        }
    }

    private static func relatedClasses(_ one: String, _ other: String, index: JavaIndex) async -> Bool {
        if one == "java.lang.Object" || other == "java.lang.Object" {
            return true
        }
        // A class the index doesn't have could extend anything.
        guard await index.classStub(qualifiedName: one) != nil, await index.classStub(qualifiedName: other) != nil else {
            return true
        }
        if await JavaMemberLookup.supertypeClosure(of: one, index: index).contains(other) {
            return true
        }
        return await JavaMemberLookup.supertypeClosure(of: other, index: index).contains(one)
    }

    private static func accepts(_ name: String, boxed primitive: JavaPrimitive) -> Bool {
        let boxes: [JavaPrimitive: String] = [
            .boolean: "Boolean", .byte: "Byte", .char: "Character", .short: "Short",
            .int: "Integer", .long: "Long", .float: "Float", .double: "Double"
        ]
        if name == "java.lang.Object" || name == "java.lang.\(boxes[primitive] ?? "")" {
            return true
        }
        let numberTypes = [
            "java.lang.Number", "java.lang.Comparable", "java.lang.Serializable", "java.io.Serializable"
        ]
        return primitive != .boolean && numberTypes.contains(name)
    }
}
