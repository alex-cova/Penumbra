import Foundation

/// The parameters a call reaches in another file or a library that are promised `@NonNull`, resolved before the
/// (synchronous) interpreter runs and kept on the tree's declaration cache by argument index, keyed by the start of the
/// call's name node (a creation's type node). The pipeline runs it when `null-argument` or `nullable-argument` is on.
///
/// The consumer is the caller: passing `null`, or a value that is null on some path, to a parameter that forbids it. A
/// verdict stands only when every method or constructor the call can still reach (after narrowing by argument types)
/// promises `@NonNull` at that index; an overload that says nothing there removes it. A method of the same file is
/// answered by `JavaFlowFileFacts` and is not resolved here. Only a name some stub promises a `@NonNull` parameter for
/// (`JavaNullnessNames.nonNullParameters`) is ever resolved.
enum JavaParameterNullness {
    static let maxResolutions = 250

    static func prepare(context: JavaInspectionContext) async {
        guard JavaFlowContracts.enabled else { return }
        let cache = context.tree.declarationCache
        let names = await context.index.nullnessNames()
        if names.shards.nonNullParameters.isEmpty && names.buffers.nonNullParameters.isEmpty {
            cache.storeNonNullParameters([:])
            return
        }
        func promised(_ name: String) -> Bool { names.shards.nonNullParameters.contains(name) || names.buffers.nonNullParameters.contains(name) }

        var sites: [SyntaxNode] = []
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            switch node.type {
            case "method_invocation":
                if let name = node.child(byFieldName: "name")?.text, promised(name), argumentsCouldBeNull(node),
                   !cache.flowFacts.reachesMethodOfThisFile(node) {
                    sites.append(node)
                }
            case "object_creation_expression":
                if !node.isQualifiedCreation, let name = creationName(node)?.last, promised(String(name)), argumentsCouldBeNull(node),
                   cache.flowFacts.nonNullParameters(ofCreation: node) == nil {
                    sites.append(node)
                }
            default:
                break
            }
            stack.append(contentsOf: node.namedChildren)
        }
        sites.sort { $0.startByte < $1.startByte }
        let verdicts = await resolveAll(sites, context: context)
        if Task.isCancelled { return }
        cache.storeNonNullParameters(verdicts)
    }

    /// The node whose start keys a site's verdict: a call's name, a creation's type.
    static func keyNode(of site: SyntaxNode) -> SyntaxNode? {
        site.type == "method_invocation" ? site.child(byFieldName: "name") : site.child(byFieldName: "type")
    }

    private static func resolveAll(_ sites: [SyntaxNode], context: JavaInspectionContext) async -> [Int: [Int: String]] {
        var verdicts: [Int: [Int: String]] = [:]
        var seen: [String: [Int: String]?] = [:]
        var resolutions = 0
        for site in sites {
            if Task.isCancelled { break }
            guard let keyNode = keyNode(of: site) else { continue }
            let receiver = site.type == "method_invocation" ? site.child(byFieldName: "object")?.text ?? "" : ""
            let key = "\(site.type)|\(receiver)|\(keyNode.text)|\(JavaSyntaxLists.argumentCount(of: site))|\(enclosingMemberStart(of: site))"
            if let known = seen[key] {
                if let parameters = known { verdicts[keyNode.startByte] = parameters }
                continue
            }
            guard resolutions < maxResolutions else { break }
            resolutions += 1
            let parameters = await resolve(site, context: context)
            seen[key] = .some(parameters)
            if let parameters { verdicts[keyNode.startByte] = parameters }
        }
        return verdicts
    }

    private static func resolve(_ site: SyntaxNode, context: JavaInspectionContext) async -> [Int: String]? {
        let session = JavaInspectionSupport.session(for: context, at: site.startByte)
        if site.type == "object_creation_expression" {
            guard let components = creationName(site) else { return nil }
            guard let resolved = await session.resolveType(components: components.map(String.init)), case .classType = resolved else { return nil }
            let arity = JavaSyntaxLists.count(site.child(byFieldName: "arguments"))
            let fitting = await JavaMemberLookup.constructors(of: resolved, context: session.context, index: session.index).filter {
                $0.parameters.count == arity && !$0.modifiers.contains(.varargs)
            }
            return agreed(fitting)
        }
        // A call with no receiver, or on `this`/`super`, may reach a method the buffer's own class inherits, and that class
        // is not in the index. Making it visible switches off the shared member cache, so only those calls pay for it.
        let object = site.child(byFieldName: "object")
        if object == nil || object?.type == "this" || object?.type == "super" {
            return await session.withBufferVisible(context: context) { await judge(site, session: session) }
        }
        return await judge(site, session: session)
    }

    private static func judge(_ call: SyntaxNode, session: JavaNavigationSession) async -> [Int: String]? {
        let resolution = await session.methodCallResolution(call)
        guard !resolution.targets.isEmpty else { return nil }
        let narrowed = await session.refine(resolution.targets, arguments: call.child(byFieldName: "arguments"))
        let targets = narrowed.targets.isEmpty ? resolution.targets : narrowed.targets
        let arity = JavaSyntaxLists.count(call.child(byFieldName: "arguments"))
        let fitting = targets.map(\.method).filter { $0.parameters.count == arity && !$0.modifiers.contains(.varargs) }
        guard fitting.count == targets.count else { return nil }
        return agreed(fitting)
    }

    /// The indexes at which every candidate promises `@NonNull`, with the first candidate's parameter name.
    private static func agreed(_ candidates: [JavaMethodStub]) -> [Int: String]? {
        guard let first = candidates.first else { return nil }
        var result: [Int: String] = [:]
        for (index, parameter) in first.parameters.enumerated() where parameter.nullness == .nonNull {
            if candidates.allSatisfy({ $0.parameters.indices.contains(index) && $0.parameters[index].nullness == .nonNull }) {
                result[index] = parameter.name ?? "#\(index + 1)"
            }
        }
        return result.isEmpty ? nil : result
    }

    /// The simple name of the type a `new T(...)` creates, or nil for anything else.
    static func creationSimpleName(_ creation: SyntaxNode) -> String? {
        guard creation.type == "object_creation_expression", !creation.isQualifiedCreation else { return nil }
        return creationName(creation)?.last.map(String.init)
    }

    private static func creationName(_ creation: SyntaxNode) -> [Substring]? {
        guard let type = creation.child(byFieldName: "type") else { return nil }
        let named = type.type == "generic_type" ? (type.namedChild(at: 0) ?? type) : type
        guard named.type == "type_identifier" || named.type == "scoped_type_identifier" else { return nil }
        return named.text.split(separator: ".")
    }

    /// Whether any argument can be null: a literal (other than `null`) or a `new` cannot, and neither can a call with no
    /// arguments to fill.
    private static func argumentsCouldBeNull(_ site: SyntaxNode) -> Bool {
        guard let arguments = site.child(byFieldName: "arguments") else { return false }
        let certain: Set<String> = [
            "string_literal", "decimal_integer_literal", "hex_integer_literal", "octal_integer_literal", "binary_integer_literal",
            "decimal_floating_point_literal", "character_literal", "true", "false", "object_creation_expression", "array_creation_expression",
            "lambda_expression", "method_reference", "class_literal", "this",
        ]
        return arguments.namedChildren.contains { !$0.type.hasSuffix("comment") && !certain.contains($0.type) }
    }

    private static func enclosingMemberStart(of node: SyntaxNode) -> Int {
        var current = node.parent
        while let candidate = current {
            if candidate.type == "method_declaration" || candidate.type == "constructor_declaration" || candidate.type == "lambda_expression" {
                return candidate.startByte
            }
            current = candidate.parent
        }
        return -1
    }
}
