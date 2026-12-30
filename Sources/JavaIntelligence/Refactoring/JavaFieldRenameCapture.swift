import EditorIntelligence
import Foundation

/// What renaming a field would change the meaning of: uses that a local or a nested class's field would hide, and
/// uses of the new name the renamed field would take over.
struct JavaFieldRenameCapture {
    struct Field {
        let owner: JavaClassStub
        let name: String
        let isStatic: Bool
        let isPrivate: Bool
    }

    enum Qualification {
        case plain
        case qualified(String)
        case impossible
    }

    struct Outcome {
        var entries: [WorkspaceEditPlanEntry]
        var qualified = 0
        var problem: String?
    }

    let environment: JavaReferenceEnvironment
    let candidates: any JavaUsageCandidateSource
    let roots: [URL]
    let newName: String

    private var index: JavaIndex { environment.index }

    /// The rename's entries with the uses that need it qualified, or why that isn't possible.
    func qualifying(_ entries: [WorkspaceEditPlanEntry], field: Field) async -> Outcome {
        var outcome = Outcome(entries: entries)
        var files: [String: (scopes: JavaClassScopes, text: String)] = [:]
        var hasQualifiedUse = false
        for (position, entry) in entries.enumerated() where !entry.isReadOnly {
            let path = entry.url.standardizedFileURL.path
            if files[path] == nil {
                guard let text = await environment.text(of: entry.url), let tree = JavaSyntaxParser().parse(text) else {
                    continue
                }
                files[path] = (JavaClassScopes(tree: tree, url: entry.url, index: index), text)
            }
            guard let file = files[path] else {
                continue
            }
            let offset = JavaNavigationText.utf8ByteOffset(forUTF16Offset: entry.range.start.utf16Offset, in: file.text)
            let node = file.scopes.tree.node(atByteOffset: offset)
            hasQualifiedUse = hasQualifiedUse || Self.isThroughExpression(node)
            // A compact constructor's component names are its parameters.
            guard JavaRenameCapture.isExpressionName(node), !Self.isInCompactConstructor(node) else {
                continue
            }
            switch await qualification(of: field, at: node, in: file.scopes) {
            case .plain:
                break
            case .qualified(let text):
                outcome.entries[position] = entry.replacing(newText: text)
                outcome.qualified += 1
            case .impossible:
                outcome.problem = "\(newName) would hide the renamed field in \(entry.url.lastPathComponent)."
                return outcome
            }
        }
        if hasQualifiedUse, !field.isPrivate,
           let hiding = await subclasses(of: field.owner.qualifiedName).first(where: { stub in
               stub.fields.contains { $0.name == newName }
           }) {
            outcome.problem = "\(hiding.simpleName) declares its own \(newName); uses through it would find that field."
        }
        return outcome
    }

    /// `object.field`, where `object` isn't `this` or `super`.
    private static func isThroughExpression(_ node: SyntaxNode) -> Bool {
        guard let access = node.parent, access.type == "field_access",
              access.child(byFieldName: "field")?.byteRange == node.byteRange else {
            return false
        }
        return !["this", "super"].contains(access.child(byFieldName: "object")?.type ?? "")
    }

    private static func isInCompactConstructor(_ node: SyntaxNode) -> Bool {
        var current = node.parent
        while let next = current {
            if next.type == "compact_constructor_declaration" {
                return true
            }
            current = next.parent
        }
        return false
    }

    /// How the unqualified use of `field` at `node` has to be written to keep meaning the field.
    private func qualification(of field: Field, at node: SyntaxNode, in scopes: JavaClassScopes) async -> Qualification {
        // A case label of an enum switch names the constant of the selector's enum.
        if node.parent?.type == "switch_label", field.owner.kind == .enumKind {
            return .plain
        }
        let tree = scopes.tree
        let locals = JavaScopeTree.locals(in: tree, enclosingExecutableAtByteOffset: node.startByte)
            ?? tree.scopeTree(for: scopes.url).locals(atByteOffset: node.startByte)
        var shadowed = locals.contains { $0.name == newName }
        let enclosing = await scopes.enclosing(node)
        let carrier = enclosing.firstIndex { $0.types.contains(field.owner.qualifiedName) }
        // A class between the use and the one that has the field, or that one itself, may declare the new name.
        for scope in enclosing[..<(carrier ?? enclosing.count)] where await scopes.hasField(newName, in: scope) {
            shadowed = true
        }
        let hidden = carrier.map { enclosing[$0].fieldNames.contains(newName) } ?? false
        guard shadowed || hidden else {
            return .plain
        }
        // A case label takes a plain name only.
        if node.parent?.type == "switch_label" {
            return .impossible
        }
        if field.isStatic {
            let package = field.owner.packageName
            let samePackage = !package.isEmpty && scopes.packageName == package
            let type = samePackage ? String(field.owner.qualifiedName.dropFirst(package.count + 1)) : field.owner.qualifiedName
            return .qualified("\(type).\(newName)")
        }
        guard let carrier else {
            return .impossible
        }
        if carrier == 0 {
            return .qualified(hidden ? "super.\(newName)" : "this.\(newName)")
        }
        guard !hidden, let name = JavaClassScopes.name(of: enclosing[carrier].body) else {
            return .impossible
        }
        return .qualified("\(name).this.\(newName)")
    }

    /// Why the renamed field would take over a use of `newName`, or hide an inherited field someone reads.
    func takeoverProblem(of field: Field) async -> String? {
        let ownerClosure = await JavaMemberLookup.supertypeClosure(of: field.owner.qualifiedName, index: index)
        for site in await bodies(seeing: field) {
            let scopes = JavaClassScopes(tree: site.tree, url: site.url, index: index)
            let scope = await scopes.scope(of: site.node)
            // A subclass that already finds a field of that name below the renamed one keeps finding it.
            if scope.types != ownerClosure {
                if scope.fieldNames.contains(newName) {
                    continue
                }
                if await declares(newName, anyOf: scope.types.subtracting(ownerClosure)) {
                    continue
                }
            }
            if let problem = await takenUse(in: site, scopes: scopes) {
                return problem
            }
        }
        return await hiddenInheritedUse(of: field, closure: ownerClosure)
    }

    /// The bodies whose simple names can find the field: its class, and unless it is private, subclasses.
    private func bodies(seeing field: Field) async -> [JavaImplementationSites.Site] {
        var classes = [field.owner]
        if !field.isPrivate {
            classes += await subclasses(of: field.owner.qualifiedName)
        }
        var result: [JavaImplementationSites.Site] = []
        for stub in classes {
            guard case .source(let file, _) = stub.origin, let text = await environment.text(of: file),
                  let tree = JavaSyntaxParser().parse(text) else {
                continue
            }
            let scopes = JavaClassScopes(tree: tree, url: file, index: index)
            if let body = scopes.body(of: stub.qualifiedName) {
                result.append(JavaImplementationSites.Site(url: file, source: text, tree: tree, node: body))
            }
        }
        if !field.isPrivate {
            let sites = JavaImplementationSites(environment: environment, candidates: candidates, roots: roots)
            result += await sites.implementingBodies(mentioning: [newName], owners: [field.owner.qualifiedName])
        }
        return result
    }

    func subclasses(of owner: String) async -> [JavaClassStub] {
        var result: [JavaClassStub] = []
        for stub in await index.projectClassStubs() where stub.qualifiedName != owner {
            if await JavaMemberLookup.supertypeClosure(of: stub.qualifiedName, index: index).contains(owner) {
                result.append(stub)
            }
        }
        return result
    }

    private func declares(_ name: String, anyOf types: Set<String>) async -> Bool {
        for type in types where await index.classStub(qualifiedName: type)?.fields.contains(where: { $0.name == name }) == true {
            return true
        }
        return false
    }

    private func takenUse(in site: JavaImplementationSites.Site, scopes: JavaClassScopes) async -> String? {
        var uses: [(node: SyntaxNode, throughThis: Bool)] = []
        site.node.forEachDescendant { node in
            if JavaRenameCapture.isExpressionName(node), node.text == newName {
                uses.append((node, false))
            } else if node.type == "field_access", node.child(byFieldName: "object")?.type == "this",
                      let name = node.child(byFieldName: "field"), name.text == newName {
                uses.append((name, true))
            }
        }
        for use in uses {
            let locals = JavaScopeTree.locals(in: site.tree, enclosingExecutableAtByteOffset: use.node.startByte)
                ?? site.tree.scopeTree(for: site.url).locals(atByteOffset: use.node.startByte)
            if !use.throughThis, locals.contains(where: { $0.name == newName }) {
                continue
            }
            var found = false
            for scope in await scopes.enclosing(use.node) {
                if scope.body.byteRange == site.node.byteRange {
                    break
                }
                if await scopes.hasField(newName, in: scope) {
                    found = true
                }
            }
            if !found {
                let file = site.url.lastPathComponent
                return "\(newName) is already used in \(file) for something else; the renamed field would take over that use."
            }
        }
        return nil
    }

    /// `object.newName` that reads an inherited field through the renamed field's class.
    private func hiddenInheritedUse(of field: Field, closure: Set<String>) async -> String? {
        for type in closure where type != field.owner.qualifiedName {
            let inherited = await index.classStub(qualifiedName: type)?.fields.first { field in
                field.name == newName && !field.modifiers.contains(.privateFlag)
            }
            guard inherited != nil else {
                continue
            }
            let usages = await JavaUsageSearch.collect(
                .field(declaringClass: type, name: newName), candidates: candidates, roots: roots,
                environment: environment, includeDeclarations: false
            )
            for usage in usages where await reads(usage, through: field.owner.qualifiedName) {
                return "\(type).\(newName) is read through \(field.owner.simpleName); the renamed field would hide it."
            }
        }
        return nil
    }

    /// Whether a qualified use goes through an expression of `owner` or one of its subclasses.
    private func reads(_ usage: JavaUsage, through owner: String) async -> Bool {
        guard let text = await environment.text(of: usage.url), let tree = JavaSyntaxParser().parse(text) else {
            return true
        }
        let node = tree.node(atByteOffset: usage.byteRange.lowerBound)
        guard let access = node.parent, access.type == "field_access",
              let object = access.child(byFieldName: "object"), object.type != "this", object.type != "super" else {
            return false
        }
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: usage.url)
        let context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: node.startByte)
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            tree.visibleLocals(atByteOffset: node.startByte), context: context, index: index
        )
        let typed = await JavaExpressionTyper.typeOfExpression(object.text, locals: locals, context: context, index: index)
        guard let name = typed?.type.erasedQualifiedName else {
            return true
        }
        return await JavaMemberLookup.supertypeClosure(of: name, index: index).contains(owner)
    }
}
