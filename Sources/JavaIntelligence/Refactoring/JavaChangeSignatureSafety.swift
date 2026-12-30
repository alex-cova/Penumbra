import Foundation

/// What a signature change could silently break: names a renamed parameter would capture, calls that would switch
/// methods, and a delegate that would call itself.
extension JavaChangeSignature {
    struct Project: Sendable {
        let environment: JavaReferenceEnvironment
        let candidates: any JavaUsageCandidateSource
        let roots: [URL]
    }

    struct Change: Sendable {
        let members: [JavaMethodFamilyMember]
        let parameters: [JavaSignatureParameter]
        let oldTypes: [String]
        let oldName: String
        let newName: String
        let usages: [JavaUsage]
        let isConstructor: Bool
        let keepsDelegate: Bool

        /// Whether the parameter list itself changes, not only the names.
        var changesTypes: Bool {
            parameters.count != oldTypes.count || parameters.enumerated().contains { position, parameter in
                parameter.oldIndex != position || !JavaChangeSignature.sameType(parameter.type, oldTypes[position])
            }
        }
    }

    // MARK: - Names inside the declarations

    /// Why a new or renamed parameter would change what a name in one of the bodies means.
    static func captureProblem(
        in declarations: [Declaration], parameters: [JavaSignatureParameter], primaryNames: [String], index: JavaIndex
    ) async -> String? {
        for declaration in declarations {
            let own = JavaSyntaxLists.parameters(declaration.list).map { nameNode(of: $0) }
            guard own.count == primaryNames.count, let body = declaration.node.child(byFieldName: "body") else {
                continue
            }
            var kept: Set<Range<Int>> = []
            var renamedUses: [(name: String, uses: Set<Range<Int>>)] = []
            for parameter in parameters {
                guard let old = parameter.oldIndex, let node = own[old] else {
                    renamedUses.append((parameter.name, []))
                    continue
                }
                let uses = Set(JavaLocalUsages.usages(
                    ofDeclaration: node.byteRange, file: declaration.url, source: declaration.text, tree: declaration.tree
                ).map(\.byteRange))
                kept.formUnion(uses)
                if node.text == primaryNames[old], parameter.name != node.text {
                    renamedUses.append((parameter.name, uses))
                }
            }
            for (name, uses) in renamedUses {
                let place = declaration.url.lastPathComponent
                if JavaRenameCapture.declaredNames(in: body, of: declaration.tree, url: declaration.url).contains(name) {
                    return "\(name) is already a variable in the method in \(place)."
                }
                if JavaEvaluationSafety.contains(body, where: { node in
                    JavaRenameCapture.isExpressionName(node) && node.text == name && !kept.contains(node.byteRange)
                }) {
                    return "\(name) already means something else in the method in \(place); the parameter would take over those uses."
                }
                if await fieldHides(name, uses: uses, declaration: declaration, body: body, index: index) {
                    return "A class inside the method in \(place) has a field named \(name), which would hide the parameter."
                }
            }
        }
        return nil
    }

    private static func fieldHides(
        _ name: String, uses: Set<Range<Int>>, declaration: Declaration, body: SyntaxNode, index: JavaIndex
    ) async -> Bool {
        let scopes = JavaClassScopes(tree: declaration.tree, url: declaration.url, index: index)
        for use in uses {
            let node = declaration.tree.node(inByteRange: use)
            for scope in await scopes.enclosing(node) where body.byteRange.contains(scope.body.startByte) {
                if await scopes.hasField(name, in: scope) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Which method a call reaches

    /// Why calls would reach a different method or constructor after the change.
    static func dispatchProblem(_ change: Change, project: Project) async -> String? {
        let environment = project.environment
        var signatures: [JavaOverloadClash.Signature] = []
        var stubs: [JavaClassStub] = []
        for member in change.members {
            guard let stub = await environment.index.classStub(qualifiedName: member.declaringClass) else {
                return "\(member.declaringClass) could not be found in the project index."
            }
            stubs.append(stub)
            signatures.append(await JavaOverloadClash.signature(
                written: change.parameters.map(\.type), declaredOn: stub, environment: environment
            ))
        }
        if change.keepsDelegate, change.oldName == change.newName, let stub = stubs.first {
            let old = await JavaOverloadClash.signature(of: change.members[0].method, declaredOn: stub, environment: environment)
            if await JavaOverloadClash.competes(old, signatures[0], index: environment.index) {
                return "The delegate would call itself: the new parameters take the same arguments as the old ones."
            }
        }
        if change.isConstructor {
            return await constructorProblem(change, stub: stubs.first, signature: signatures.first, environment: environment)
        }
        let conflicts = JavaMethodNameConflicts(environment: environment, candidates: project.candidates, roots: project.roots)
        return await conflicts.problem(JavaMethodNameConflicts.Change(
            members: change.members, signatures: signatures, oldName: change.oldName, newName: change.newName,
            usages: change.usages
        ))
    }

    private static func constructorProblem(
        _ change: Change, stub: JavaClassStub?, signature: JavaOverloadClash.Signature?, environment: JavaReferenceEnvironment
    ) async -> String? {
        guard let stub, let signature else {
            return nil
        }
        for method in stub.methods where method.isConstructor && method != change.members.first?.method {
            let other = await JavaOverloadClash.signature(of: method, declaredOn: stub, environment: environment)
            // The same parameters don't compile, and the plan warns.
            guard signature.keys != other.keys else {
                continue
            }
            if await JavaOverloadClash.competes(signature, other, index: environment.index) {
                return "\(stub.simpleName) has a constructor taking (\(other.keys.joined(separator: ", "))), which takes the "
                    + "same arguments; `new` calls could switch between the two."
            }
        }
        return nil
    }
}
