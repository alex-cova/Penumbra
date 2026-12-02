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
        let names = await context.index.nullnessNames()
        /// An argument of a call that some stub gives a `@NonNull` parameter: what is passed matters to `nullable-argument`.
        let argumentMatters: (SyntaxNode) -> Bool = { outer in
            guard let name = outer.type == "method_invocation" ? outer.child(byFieldName: "name")?.text : JavaParameterNullness.creationSimpleName(outer) else { return false }
            return names.shards.nonNullParameters.contains(name) || names.buffers.nonNullParameters.contains(name)
        }
        if names.shards.nullableMethods.isEmpty && names.buffers.nullableMethods.isEmpty {
            cache.storeCalleeNullness([:])
            return
        }
        var calls: [SyntaxNode] = []
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "method_invocation", let name = node.child(byFieldName: "name")?.text,
               names.shards.nullableMethods.contains(name) || names.buffers.nullableMethods.contains(name),
               resultMatters(node, argumentMatters: argumentMatters), cache.flowFacts.nullness(ofCall: node) == nil {
                calls.append(node)
            }
            stack.append(contentsOf: node.namedChildren)
        }
        calls.sort { $0.startByte < $1.startByte }

        let verdicts = await resolveAll(calls, context: context)
        if Task.isCancelled { return }
        cache.storeCalleeNullness(verdicts)
    }

    private static func resolveAll(_ calls: [SyntaxNode], context: JavaInspectionContext) async -> [Int: JavaNullness] {
        var verdicts: [Int: JavaNullness] = [:]
        var seen: [String: JavaNullness?] = [:]
        var resolutions = 0
        for call in calls {
            if Task.isCancelled { break }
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
        return verdicts
    }

    private static func resolve(_ call: SyntaxNode, context: JavaInspectionContext) async -> JavaNullness? {
        let session = JavaInspectionSupport.session(for: context, at: call.startByte)
        // A call with no receiver, or on `this`/`super`, may reach a method the buffer's own class inherits, and that class
        // is not in the index. Making it visible switches off the shared member cache, so only those calls pay for it.
        let object = call.child(byFieldName: "object")
        if object == nil || object?.type == "this" || object?.type == "super" {
            return await session.withBufferVisible(context: context) { await judge(call, session: session) }
        }
        return await judge(call, session: session)
    }

    private static func judge(_ call: SyntaxNode, session: JavaNavigationSession) async -> JavaNullness? {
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
    private static func resultMatters(_ call: SyntaxNode, argumentMatters: (SyntaxNode) -> Bool) -> Bool {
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
            case "argument_list":
                guard let outer = parent.parent else { return false }
                return argumentMatters(outer)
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

extension JavaNavigationSession {
    /// Runs `body` with this buffer's own classes in the index's reach (`JavaIndex.liveStubs`) and its text available to the
    /// member walk. A member the buffer's class inherits (`find(k)`, `this.f`, a bare `field`) is looked up on that class,
    /// which is not in the index, and the walk reads a source class's declaring file for its imports.
    func withBufferVisible<T>(context: JavaInspectionContext, _ body: () async -> T) async -> T {
        let path = context.url.standardizedFileURL.path
        let buffer = context.source
        return await withLiveStubs {
            await JavaMemberLookup.$sourceTextProvider.withValue({ @Sendable url in
                url.standardizedFileURL.path == path ? buffer : nil
            }) {
                await body()
            }
        }
    }
}
