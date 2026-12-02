import Foundation

/// What the annotations on the method a call reaches promise about its result, for the calls whose result the flow
/// analysis could use, resolved before the (synchronous) interpreter runs and kept on the tree's declaration cache by
/// the call's start byte. The pipeline runs it once per pass, like `JavaInheritedFields.prepare`.
///
/// A call is resolved the way Go to Definition resolves it (`methodCallResolution`, then `refine` to pick among
/// overloads by argument types), and the verdict stands only when every candidate that remains promises the same thing:
/// two overloads that disagree, or one that says nothing, leave the call without one. A call whose receiver cannot be
/// typed is skipped, and only `@Nullable` verdicts are kept. Methods of the same file are answered by `JavaFlowFileFacts`
/// first and are not resolved here.
enum JavaCallNullness {
    /// Resolutions per pass. Resolving a call types its receiver, which costs far more than reading a verdict, so a file
    /// with more calls than this keeps the first ones and leaves the rest unresolved (unknown, never wrong).
    static let maxResolutions = 250

    static func prepare(context: JavaInspectionContext) async {
        guard JavaFlowContracts.enabled else { return }
        let cache = context.tree.declarationCache
        // Only a call to a method whose name some shard or open buffer promises `@Nullable` can have a verdict, so the
        // calls of every other name are never resolved: that is almost all of them.
        let names = await context.index.nullableMethodNames()
        if names.shards.isEmpty && names.buffers.isEmpty {
            cache.storeCalleeNullness([:])
            return
        }
        var calls: [SyntaxNode] = []
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "method_invocation", let name = node.child(byFieldName: "name")?.text,
               names.shards.contains(name) || names.buffers.contains(name),
               resultMatters(node), cache.flowFacts.nullness(ofCall: node) == nil {
                calls.append(node)
            }
            stack.append(contentsOf: node.namedChildren)
        }
        calls.sort { $0.startByte < $1.startByte }

        var verdicts: [Int: JavaNullness] = [:]
        var seen: [String: JavaNullness?] = [:]
        var resolutions = 0
        for call in calls {
            if Task.isCancelled { return }
            guard let nameNode = call.child(byFieldName: "name") else { continue }
            let name = nameNode.text
            // The same receiver text, name and arity in one method reach the same method: resolve it once.
            let key = "\(enclosingMethodStart(of: call))|\(call.child(byFieldName: "object")?.text ?? "")|\(name)|\(JavaSyntaxLists.argumentCount(of: call))"
            if let known = seen[key] {
                if let verdict = known { verdicts[nameNode.startByte] = verdict }
                continue
            }
            guard resolutions < maxResolutions else { break }
            resolutions += 1
            let verdict = await resolve(call, context: context)
            seen[key] = .some(verdict)
            if let verdict { verdicts[nameNode.startByte] = verdict }
        }
        cache.storeCalleeNullness(verdicts)
    }

    private static func resolve(_ call: SyntaxNode, context: JavaInspectionContext) async -> JavaNullness? {
        let session = JavaInspectionSupport.session(for: context, at: call.startByte)
        let resolution = await session.methodCallResolution(call)
        guard !resolution.targets.isEmpty else { return nil }
        let narrowed = await session.refine(resolution.targets, arguments: call.child(byFieldName: "arguments"))
        let targets = narrowed.targets.isEmpty ? resolution.targets : narrowed.targets
        let promises = Set(targets.map { $0.method.returnNullness })
        guard promises.count == 1, let only = promises.first, only == .nullable else { return nil }
        // Only `@Nullable` is kept. A `@NonNull` answer would let `if (x == null)` against it be reported as always false,
        // and a defensive check against somebody else's annotation is deliberate (as it is against a `@NonNull` parameter).
        return .nullable
    }

    /// Whether anything is done with the call's result that the analysis can use: it is dereferenced, stored in a variable,
    /// or compared with `null`. A call as a statement, or an argument of another call, is not worth a resolution.
    private static func resultMatters(_ call: SyntaxNode) -> Bool {
        var node = call
        while let parent = node.parent {
            switch parent.type {
            case "parenthesized_expression", "cast_expression":
                node = parent
            case "method_invocation":
                return parent.child(byFieldName: "object")?.byteRange == node.byteRange
            case "field_access":
                return parent.child(byFieldName: "object")?.byteRange == node.byteRange
            case "array_access":
                return parent.child(byFieldName: "array")?.byteRange == node.byteRange
            case "variable_declarator":
                return parent.child(byFieldName: "value")?.byteRange == node.byteRange
            case "assignment_expression":
                return parent.child(byFieldName: "right")?.byteRange == node.byteRange
            case "binary_expression":
                return parent.operatorText == "==" || parent.operatorText == "!="
            default:
                return false
            }
        }
        return false
    }

    private static func enclosingMethodStart(of node: SyntaxNode) -> Int {
        var current = node.parent
        while let candidate = current {
            if candidate.type == "method_declaration" || candidate.type == "constructor_declaration" { return candidate.startByte }
            current = candidate.parent
        }
        return -1
    }
}
