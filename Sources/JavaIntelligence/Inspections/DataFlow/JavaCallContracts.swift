import Foundation

/// The `@Contract` of the method a call reaches in another file or a library, resolved before the (synchronous)
/// interpreter runs and kept on the tree's declaration cache keyed by the start of the call's name node. The pipeline runs
/// it when a null-flow rule is on. A verdict stands only when every method the call can still reach (after narrowing by
/// argument types) carries the same contract text. A method of the same file is answered by `JavaFlowFileFacts`. Only a
/// name some stub declares a contract for (`JavaNullnessNames.contractMethods`) is ever resolved.
enum JavaCallContracts {
    static let maxResolutions = 250

    static func prepare(context: JavaInspectionContext) async {
        guard JavaFlowContracts.enabled, ProcessInfo.processInfo.environment["UMBRA_JAVA_CONTRACT_ANNOTATION"] != "0" else { return }
        let cache = context.tree.declarationCache
        let names = await context.index.nullnessNames()
        if names.shards.contractMethods.isEmpty && names.buffers.contractMethods.isEmpty {
            cache.storeCallContracts([:])
            return
        }
        func declared(_ name: String) -> Bool { names.shards.contractMethods.contains(name) || names.buffers.contractMethods.contains(name) }

        var sites: [SyntaxNode] = []
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "method_invocation", let name = node.child(byFieldName: "name")?.text, declared(name),
               !cache.flowFacts.reachesMethodOfThisFile(node) {
                sites.append(node)
            }
            stack.append(contentsOf: node.namedChildren)
        }
        sites.sort { $0.startByte < $1.startByte }

        var verdicts: [Int: JavaContract] = [:]
        var seen: [String: JavaContract?] = [:]
        var resolutions = 0
        for site in sites {
            if Task.isCancelled { return }
            guard let nameNode = site.child(byFieldName: "name") else { continue }
            let receiver = site.child(byFieldName: "object")?.text ?? ""
            let key = "\(receiver)|\(nameNode.text)|\(JavaSyntaxLists.argumentCount(of: site))|\(enclosingMemberStart(of: site))"
            if let known = seen[key] {
                if let contract = known { verdicts[nameNode.startByte] = contract }
                continue
            }
            guard resolutions < maxResolutions else { break }
            resolutions += 1
            let contract = await resolve(site, context: context)
            seen[key] = .some(contract)
            if let contract { verdicts[nameNode.startByte] = contract }
        }
        if Task.isCancelled { return }
        cache.storeCallContracts(verdicts)
    }

    private static func resolve(_ call: SyntaxNode, context: JavaInspectionContext) async -> JavaContract? {
        let session = JavaInspectionSupport.session(for: context, at: call.startByte)
        let object = call.child(byFieldName: "object")
        if object == nil || object?.type == "this" || object?.type == "super" {
            return await session.withBufferVisible(context: context) { await judge(call, session: session) }
        }
        return await judge(call, session: session)
    }

    private static func judge(_ call: SyntaxNode, session: JavaNavigationSession) async -> JavaContract? {
        let resolution = await session.methodCallResolution(call)
        guard !resolution.targets.isEmpty else { return nil }
        let narrowed = await session.refine(resolution.targets, arguments: call.child(byFieldName: "arguments"))
        let targets = narrowed.targets.isEmpty ? resolution.targets : narrowed.targets
        let arity = JavaSyntaxLists.count(call.child(byFieldName: "arguments"))
        let methods = targets.map(\.method)
        guard methods.allSatisfy({ $0.parameters.count == arity && !$0.modifiers.contains(.varargs) }),
              let text = methods.first?.contract, methods.allSatisfy({ $0.contract == text }) else { return nil }
        return JavaContract.parse(text)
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
