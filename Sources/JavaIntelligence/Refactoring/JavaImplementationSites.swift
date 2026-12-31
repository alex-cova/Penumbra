import Foundation

/// Code that implements a method without a declaration the usage search reports: lambdas and method references
/// targeting its interface, and methods in anonymous classes and enum constant bodies.
struct JavaImplementationSites {
    struct Site {
        let url: URL
        let source: String
        let tree: JavaSyntaxTree
        let node: SyntaxNode
    }

    struct Functional {
        var lambdas: [Site] = []
        var references: [Site] = []
        /// In files that name the interface, with a target nothing could type.
        var unknown: [Site] = []
    }

    let environment: JavaReferenceEnvironment
    let candidates: any JavaUsageCandidateSource
    let roots: [URL]

    private var index: JavaIndex { environment.index }

    /// Anonymous class and enum constant bodies that extend one of `owners`, in files mentioning one of `names`.
    func implementingBodies(mentioning names: [String], owners: Set<String>) async -> [Site] {
        var files: Set<URL> = []
        for name in names {
            files.formUnion(await candidates.candidateFiles(containing: name, in: roots).map(\.standardizedFileURL))
        }
        var result: [Site] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let text = await environment.text(of: file), let tree = JavaSyntaxParser().parse(text) else {
                continue
            }
            var bodies: [(body: SyntaxNode, type: SyntaxNode)] = []
            tree.rootNode.forEachDescendant { node in
                if let found = Self.implementingBody(node) {
                    bodies.append(found)
                }
            }
            for (body, typeNode) in bodies where await extends(typeNode, one: owners, tree: tree, url: file) {
                result.append(Site(url: file, source: text, tree: tree, node: body))
            }
        }
        return result
    }

    /// Methods in anonymous classes and enum constants that override a member of the family. They have no stubs, so
    /// the usage search doesn't report their declarations.
    func overridingMethods(of members: [JavaMethodFamilyMember], name: String) async -> [Site] {
        let overridable = members.filter { JavaSuperMethods.isOverridable($0.method) }
        guard !overridable.isEmpty else {
            return []
        }
        let bodies = await implementingBodies(mentioning: [name], owners: Set(overridable.map(\.declaringClass)))
        var variables: [Set<String>] = []
        for member in overridable {
            let owner = await index.classStub(qualifiedName: member.declaringClass)
            variables.append(Set((owner?.typeParameters ?? []).map(\.name) + member.method.typeParameters.map(\.name)))
        }
        var result: [Site] = []
        for body in bodies {
            for method in body.node.namedChildren(ofType: "method_declaration") where method.child(byFieldName: "name")?.text == name {
                let keys = JavaTypeKeys.keys(of: method)
                let matches = zip(overridable, variables).contains { member, names in
                    JavaNavigationSession.overrides(candidate: keys, target: member.method, typeVariables: names)
                }
                if matches {
                    result.append(Site(url: body.url, source: body.source, tree: body.tree, node: method))
                }
            }
        }
        return result
    }

    /// ``overridingMethods(of:name:)`` as declaration usages of the name.
    func overrides(of members: [JavaMethodFamilyMember], name: String) async -> [JavaUsage] {
        await overridingMethods(of: members, name: name).compactMap(Self.declarationUsage)
    }

    static func declarationUsage(_ site: Site) -> JavaUsage? {
        site.node.child(byFieldName: "name").map { name in
            JavaUsageLocator(url: site.url, text: site.source).usage(byteRange: name.byteRange, kind: .declaration, confidence: .exact)
        }
    }

    /// Lambdas with `arity` parameters (any arity when nil) and method references that implement
    /// one of `owners`, which are interfaces. `files` restricts the scan to known project files
    /// instead of walking `roots`.
    func functionalSites(arity: Int?, owners: Set<String>, files restricted: [URL]? = nil) async -> Functional {
        let files: [URL]
        if let restricted {
            var seen = Set<String>()
            files = restricted.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
        } else {
            let scan = JavaTextScanCandidateSource()
            var found = Set(await scan.candidateFiles(containing: "->", in: roots))
            found.formUnion(await scan.candidateFiles(containing: "::", in: roots))
            files = found.sorted { $0.path < $1.path }
        }
        let simpleNames = owners.map { String($0.split(separator: ".").last ?? "") }
        var result = Functional()
        for file in files {
            guard let text = await environment.text(of: file), let tree = JavaSyntaxParser().parse(text) else {
                continue
            }
            var nodes: [SyntaxNode] = []
            tree.rootNode.forEachDescendant { node in
                let isLambda = node.type == "lambda_expression"
                if node.type == "method_reference" || isLambda && (arity == nil || JavaExpressionTyper.lambdaParameters(of: node).count == arity) {
                    nodes.append(node)
                }
            }
            for node in nodes {
                let site = Site(url: file, source: text, tree: tree, node: node)
                let targets = await targetNames(of: node, tree: tree, url: file)
                var matches = !owners.isDisjoint(with: targets)
                if !matches, !targets.isEmpty {
                    for target in targets {
                        let closure = await JavaMemberLookup.supertypeClosure(of: target, index: index)
                        if !owners.isDisjoint(with: closure) {
                            matches = true
                            break
                        }
                    }
                }
                if matches {
                    if node.type == "lambda_expression" {
                        result.lambdas.append(site)
                    } else {
                        result.references.append(site)
                    }
                } else if targets.isEmpty, simpleNames.contains(where: text.contains) {
                    result.unknown.append(site)
                }
            }
        }
        return result
    }

    /// The body of an anonymous class or enum constant, with the type it extends.
    private static func implementingBody(_ node: SyntaxNode) -> (body: SyntaxNode, type: SyntaxNode)? {
        if node.type == "object_creation_expression", let body = node.firstNamedChild(ofType: "class_body"),
           let type = node.child(byFieldName: "type") {
            return (body, type)
        }
        guard node.type == "enum_constant", let body = node.firstNamedChild(ofType: "class_body") else {
            return nil
        }
        var current = node.parent
        while let candidate = current, candidate.type != "enum_declaration" {
            current = candidate.parent
        }
        return current?.child(byFieldName: "name").map { (body, $0) }
    }

    private func extends(_ typeNode: SyntaxNode, one owners: Set<String>, tree: JavaSyntaxTree, url: URL) async -> Bool {
        let context = resolutionContext(tree: tree, url: url, at: typeNode.startByte)
        let resolved = await JavaTypeResolver.resolve(JavaTypeNodeConverter.convert(typeNode), context: context, index: index)
        var name = resolved.erasedQualifiedName
        if name == nil {
            // An enum's own name node.
            let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: url)
            name = fileStubs.classes.first { $0.simpleName == typeNode.text }?.qualifiedName
        }
        guard let name else {
            return false
        }
        return await !owners.isDisjoint(with: JavaMemberLookup.supertypeClosure(of: name, index: index))
    }

    private func targetNames(of node: SyntaxNode, tree: JavaSyntaxTree, url: URL) async -> Set<String> {
        guard let target = JavaExpressionTarget.target(of: node) else {
            return []
        }
        let context = resolutionContext(tree: tree, url: url, at: node.startByte)
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            tree.visibleLocals(atByteOffset: node.startByte), context: context, index: index
        )
        let types = await JavaExpressionTyper.functionalTargets(of: target, locals: locals, context: context, index: index)
        return Set(types.compactMap(\.erasedQualifiedName))
    }

    private func resolutionContext(tree: JavaSyntaxTree, url: URL, at offset: Int) -> JavaResolutionContext {
        JavaCompletionProvider.resolutionContext(
            in: tree, fileStubs: JavaSourceStubBuilder.build(tree: tree, url: url), atByteOffset: offset
        )
    }
}
