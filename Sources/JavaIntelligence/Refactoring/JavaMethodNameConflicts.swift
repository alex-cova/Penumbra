import Foundation

/// Whether calls would reach another method once a method family has `newName` and new parameters. Such a change
/// compiles and runs something else, so it is refused. A plain duplicate declaration doesn't compile; the plans
/// warn about that instead.
struct JavaMethodNameConflicts {
    struct Change {
        let members: [JavaMethodFamilyMember]
        /// The parameters each member has after the change, in `members`' order.
        let signatures: [JavaOverloadClash.Signature]
        let oldName: String
        let newName: String
        /// Usages of the old name, which will be written with the new one.
        let usages: [JavaUsage]
    }

    let environment: JavaReferenceEnvironment
    let candidates: any JavaUsageCandidateSource
    let roots: [URL]

    private var index: JavaIndex { environment.index }

    func problem(_ change: Change) async -> String? {
        let hierarchy = await Hierarchy(change.members, index: index)
        if let problem = await declaredClash(change, hierarchy: hierarchy) {
            return problem
        }
        let bodies = await implementingSites.implementingBodies(mentioning: [change.newName], owners: hierarchy.owners)
        if let problem = anonymousClash(change, bodies: bodies) {
            return problem
        }
        guard change.oldName != change.newName else {
            return nil
        }
        if let problem = await capturedCalls(change, hierarchy: hierarchy, anonymous: bodies) {
            return problem
        }
        if let problem = await staticImportClash(change) {
            return problem
        }
        return await shadowedCalls(change, owners: hierarchy.owners)
    }

    /// A file that imports the renamed method statically must not already import or call another `newName`.
    private func staticImportClash(_ change: Change) async -> String? {
        let files = Set(change.usages.filter { $0.kind == .import }.map(\.url.standardizedFileURL))
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let text = await environment.text(of: file), let tree = JavaSyntaxParser().parse(text) else {
                continue
            }
            var clashes = JavaSourceStubBuilder.build(tree: tree, url: file).imports.contains { declaration in
                declaration.isStatic && !declaration.isOnDemand && declaration.qualifiedName.hasSuffix(".\(change.newName)")
            }
            tree.rootNode.forEachDescendant { node in
                if node.type == "method_invocation", node.child(byFieldName: "object") == nil,
                   node.child(byFieldName: "name")?.text == change.newName {
                    clashes = true
                }
            }
            if clashes {
                return "\(file.lastPathComponent) imports \(change.oldName) statically and already uses another "
                    + "\(change.newName); calls could switch between the two."
            }
        }
        return nil
    }

    private var implementingSites: JavaImplementationSites {
        JavaImplementationSites(environment: environment, candidates: candidates, roots: roots)
    }

    /// The project classes above and below a method family.
    private struct Hierarchy {
        let owners: Set<String>
        /// The supertypes of each owner, itself included.
        var closures: [String: Set<String>] = [:]
        /// Project classes below an owner that don't declare a member of the family.
        var subclasses: [(name: String, closure: Set<String>)] = []

        init(_ members: [JavaMethodFamilyMember], index: JavaIndex) async {
            owners = Set(members.map(\.declaringClass))
            for owner in owners {
                closures[owner] = await JavaMemberLookup.supertypeClosure(of: owner, index: index)
            }
            for stub in await index.projectClassStubs() where !owners.contains(stub.qualifiedName) {
                let closure = await JavaMemberLookup.supertypeClosure(of: stub.qualifiedName, index: index)
                if !closure.isDisjoint(with: owners) {
                    subclasses.append((stub.qualifiedName, closure))
                }
            }
        }
    }

    // MARK: - Declarations of the new name

    private func declaredClash(_ change: Change, hierarchy: Hierarchy) async -> String? {
        for (member, signature) in zip(change.members, change.signatures) {
            let owner = member.declaringClass
            let supertypes = (hierarchy.closures[owner] ?? []).subtracting(hierarchy.owners)
            var classes = [owner] + supertypes.sorted()
            if !member.method.modifiers.contains(.privateFlag) {
                classes += hierarchy.subclasses.filter { $0.closure.contains(owner) }.map(\.name)
            }
            for name in classes {
                guard let stub = await index.classStub(qualifiedName: name) else {
                    continue
                }
                for method in stub.methods where !method.isConstructor && method.name == change.newName {
                    if change.members.contains(where: { $0.declaringClass == name && $0.method == method })
                        || (supertypes.contains(name) && method.modifiers.contains(.privateFlag)) {
                        continue
                    }
                    let other = await JavaOverloadClash.signature(of: method, declaredOn: stub, environment: environment)
                    let variables = await typeVariables(member, other: method, on: stub)
                    if Self.sameErasure(signature, other, variables: variables) {
                        if name == owner {
                            continue
                        }
                        return "\(name) also declares \(change.newName) with these parameters; one would override the "
                            + "other, and calls would run a different method."
                    }
                    if await JavaOverloadClash.competes(signature, other, index: index) {
                        return "\(name) declares \(change.newName)(\(other.keys.joined(separator: ", "))), which takes the "
                            + "same arguments; calls could switch between the two methods."
                    }
                }
            }
        }
        return nil
    }

    private func typeVariables(_ member: JavaMethodFamilyMember, other: JavaMethodStub, on stub: JavaClassStub) async -> Set<String> {
        let memberClass = await index.classStub(qualifiedName: member.declaringClass)
        let parameters = (memberClass?.typeParameters ?? []) + member.method.typeParameters
            + stub.typeParameters + other.typeParameters
        return Set(parameters.map(\.name))
    }

    private static func sameErasure(
        _ first: JavaOverloadClash.Signature, _ second: JavaOverloadClash.Signature, variables: Set<String>
    ) -> Bool {
        guard first.types.count == second.types.count else {
            return false
        }
        func isVariable(_ type: JavaTypeRef) -> Bool {
            switch type {
            case .typeVariable:
                return true
            case .unresolved(let name, _):
                return variables.contains(name)
            default:
                return false
            }
        }
        return zip(first.types, second.types).allSatisfy { one, other in
            JavaTypeKeys.parameterKey(one) == JavaTypeKeys.parameterKey(other) || isVariable(one) || isVariable(other)
        }
    }

    /// An anonymous class or enum constant with its own method of the new name would start overriding.
    private func anonymousClash(_ change: Change, bodies: [JavaImplementationSites.Site]) -> String? {
        let keys = zip(change.members, change.signatures)
            .filter { !$0.0.method.modifiers.contains(.privateFlag) }
            .map(\.1.keys)
        for site in bodies {
            for method in site.node.namedChildren(ofType: "method_declaration")
            where method.child(byFieldName: "name")?.text == change.newName && keys.contains(JavaTypeKeys.keys(of: method)) {
                return "A class in \(site.url.lastPathComponent) declares \(change.newName) with these parameters; it would "
                    + "start overriding the renamed method."
            }
        }
        return nil
    }

    // MARK: - Unqualified calls

    /// Calls of `newName` inside the family's classes that now find a method further out, which the renamed
    /// method would replace.
    private func capturedCalls(
        _ change: Change, hierarchy: Hierarchy, anonymous: [JavaImplementationSites.Site]
    ) async -> String? {
        var sites: [JavaImplementationSites.Site] = []
        let inherited = change.members.contains { !$0.method.modifiers.contains(.privateFlag) }
        for name in hierarchy.owners.sorted() + (inherited ? hierarchy.subclasses.map(\.name) : []) {
            if let site = await body(of: name) {
                sites.append(site)
            }
        }
        if inherited {
            sites += anonymous
        }
        for site in sites {
            let scopes = JavaClassScopes(tree: site.tree, url: site.url, index: index)
            let scope = await scopes.scope(of: site.node)
            if await scopes.hasMethod(change.newName, in: scope) {
                continue
            }
            var calls: [SyntaxNode] = []
            site.node.forEachDescendant { node in
                if node.type == "method_invocation", node.child(byFieldName: "object") == nil,
                   node.child(byFieldName: "name")?.text == change.newName {
                    calls.append(node)
                }
            }
            for call in calls where await !declared(change.newName, around: call, below: site.node, scopes: scopes) {
                return "\(change.newName)() is called in \(site.url.lastPathComponent) for another method; the renamed "
                    + "method would take that call."
            }
        }
        return nil
    }

    /// Calls of the old name that would find a method of the new name in a class nearer than the renamed one.
    private func shadowedCalls(_ change: Change, owners: Set<String>) async -> String? {
        var files: [String: JavaImplementationSites.Site] = [:]
        for usage in change.usages where usage.kind == .call {
            let path = usage.url.standardizedFileURL.path
            if files[path] == nil {
                guard let text = await environment.text(of: usage.url), let tree = JavaSyntaxParser().parse(text) else {
                    continue
                }
                files[path] = JavaImplementationSites.Site(url: usage.url, source: text, tree: tree, node: tree.rootNode)
            }
            guard let file = files[path] else {
                continue
            }
            let node = file.tree.node(atByteOffset: usage.byteRange.lowerBound)
            guard let call = node.parent, call.type == "method_invocation", call.child(byFieldName: "object") == nil else {
                continue
            }
            let scopes = JavaClassScopes(tree: file.tree, url: file.url, index: index)
            for scope in await scopes.enclosing(call) {
                if !scope.types.isDisjoint(with: owners) {
                    break
                }
                if await scopes.hasMethod(change.newName, in: scope) {
                    return "A call of \(change.oldName)() in \(file.url.lastPathComponent) would run the \(change.newName)() "
                        + "of the class around it instead."
                }
            }
        }
        return nil
    }

    private func body(of qualifiedName: String) async -> JavaImplementationSites.Site? {
        guard let stub = await index.classStub(qualifiedName: qualifiedName), case .source(let file, _) = stub.origin,
              let text = await environment.text(of: file), let tree = JavaSyntaxParser().parse(text) else {
            return nil
        }
        let scopes = JavaClassScopes(tree: tree, url: file, index: index)
        return scopes.body(of: qualifiedName).map { JavaImplementationSites.Site(url: file, source: text, tree: tree, node: $0) }
    }

    /// Whether a class between `call` and `outer` declares `name` itself, so the call keeps finding that one.
    private func declared(_ name: String, around call: SyntaxNode, below outer: SyntaxNode, scopes: JavaClassScopes) async -> Bool {
        for scope in await scopes.enclosing(call) {
            if scope.body.byteRange == outer.byteRange {
                return false
            }
            if await scopes.hasMethod(name, in: scope) {
                return true
            }
        }
        return false
    }
}
