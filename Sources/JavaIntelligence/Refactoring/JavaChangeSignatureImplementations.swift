import EditorIntelligence
import Foundation

/// The implementations of a changed interface method that have no declaration to rewrite: lambdas get their
/// parameter list rewritten, anything else that can't follow refuses the change.
extension JavaChangeSignature {
    /// A method in an anonymous class or enum constant that overrides the changed one.
    struct Override {
        let declaration: Declaration?
        let usage: JavaUsage?
    }

    static func overridingDeclarations(
        of members: [JavaMethodFamilyMember], name: String, project: Project
    ) async -> [Override] {
        let sites = JavaImplementationSites(environment: project.environment, candidates: project.candidates, roots: project.roots)
        return await sites.overridingMethods(of: members, name: name).map { site in
            let declaration = site.node.child(byFieldName: "parameters").map { list in
                Declaration(
                    url: site.url.standardizedFileURL, bytes: Array(site.source.utf8), tree: site.tree, node: site.node,
                    list: list, text: site.source
                )
            }
            return Override(declaration: declaration, usage: JavaImplementationSites.declarationUsage(site))
        }
    }

    struct LambdaOutcome {
        var entries: [WorkspaceEditPlanEntry] = []
        var problem: String?
    }

    /// The edits for the lambdas implementing the changed method, when its parameter list changes.
    static func lambdaEdits(_ change: Change, declarations: [Declaration], project: Project) async -> LambdaOutcome {
        var outcome = LambdaOutcome()
        let owners = await functionalInterfaces(of: change, declarations: declarations, project: project)
        guard change.changesTypes, !owners.isEmpty else {
            return outcome
        }
        let sites = JavaImplementationSites(environment: project.environment, candidates: project.candidates, roots: project.roots)
        let found = await sites.functionalSites(arity: change.oldTypes.count, owners: owners)
        if let reference = found.references.first {
            outcome.problem = "\(reference.node.text) in \(reference.url.lastPathComponent) implements \(change.oldName); "
                + "it would be passed the new parameters. Replace it with a lambda first."
            return outcome
        }
        if let unknown = found.unknown.first {
            outcome.problem = "A lambda or method reference in \(unknown.url.lastPathComponent) could implement "
                + "\(change.oldName), and what it targets couldn't be worked out."
            return outcome
        }
        for lambda in found.lambdas {
            guard let parameters = lambda.node.child(byFieldName: "parameters"),
                  let text = rewrittenParameters(of: lambda, change: change) else {
                outcome.problem = "A lambda in \(lambda.url.lastPathComponent) uses a parameter that is removed."
                return outcome
            }
            if text != parameters.text {
                outcome.entries.append(JavaRefactoringText.planEntry(
                    url: lambda.url, byteRange: parameters.byteRange, oldText: parameters.text, newText: text,
                    source: lambda.source, description: "update lambda parameters"
                ))
            }
        }
        return outcome
    }

    /// The interfaces whose lambdas implement the method: those that declare it without a body, and their
    /// sub-interfaces.
    private static func functionalInterfaces(of change: Change, declarations: [Declaration], project: Project) async -> Set<String> {
        let index = project.environment.index
        var owners: Set<String> = []
        for (member, declaration) in zip(change.members, declarations) {
            let stub = await index.classStub(qualifiedName: member.declaringClass)
            if stub?.kind == .interfaceKind, declaration.node.child(byFieldName: "body") == nil {
                owners.insert(member.declaringClass)
            }
        }
        guard !owners.isEmpty else {
            return []
        }
        for stub in await index.projectClassStubs() where stub.kind == .interfaceKind {
            if await !JavaMemberLookup.supertypeClosure(of: stub.qualifiedName, index: index).isDisjoint(with: owners) {
                owners.insert(stub.qualifiedName)
            }
        }
        return owners
    }

    /// The lambda's parameter list in the new order; nil when it uses a parameter that goes away.
    private static func rewrittenParameters(of lambda: JavaImplementationSites.Site, change: Change) -> String? {
        guard let parameters = lambda.node.child(byFieldName: "parameters") else {
            return nil
        }
        let items = parameters.type == "identifier" ? [parameters] : parameters.namedChildren.filter { !$0.isComment }
        guard items.count == change.oldTypes.count else {
            return nil
        }
        let kept = Set(change.parameters.compactMap(\.oldIndex))
        for (position, item) in items.enumerated() where !kept.contains(position) {
            let name = item.child(byFieldName: "name") ?? item
            let uses = JavaLocalUsages.usages(
                ofDeclaration: name.byteRange, file: lambda.url, source: lambda.source, tree: lambda.tree
            )
            if uses.contains(where: { $0.kind != .declaration }) {
                return nil
            }
        }
        let typed = parameters.type == "formal_parameters" && !items.isEmpty
        let usesVar = items.first?.child(byFieldName: "type")?.text == "var"
        var taken = JavaRenameCapture.identifiers(in: lambda.node)
        taken.formUnion(lambda.tree.visibleLocals(atByteOffset: lambda.node.startByte).map(\.name))
        let rewritten: [String] = change.parameters.map { parameter in
            if let old = parameter.oldIndex {
                return retyped(items[old], to: parameter.type, from: change.oldTypes[old], source: lambda.source)
            }
            var name = parameter.name
            var suffix = 1
            while !taken.insert(name).inserted {
                suffix += 1
                name = parameter.name + String(suffix)
            }
            if !typed {
                return name
            }
            return usesVar ? "var \(name)" : "\(parameter.type) \(name)"
        }
        if rewritten.count == 1, !typed, parameters.type == "identifier" {
            return rewritten[0]
        }
        return "(\(rewritten.joined(separator: ", ")))"
    }

    /// An explicitly typed lambda parameter follows a changed type; inferred and `var` ones need nothing.
    private static func retyped(_ item: SyntaxNode, to newType: String, from oldType: String, source: String) -> String {
        guard !sameType(newType, oldType), let type = item.child(byFieldName: "type"), type.text != "var" else {
            return item.text
        }
        var bytes = Array(source.utf8)[item.byteRange]
        bytes.replaceSubrange((type.startByte)..<(type.endByte), with: Array(newType.utf8))
        return String(bytes: bytes, encoding: .utf8) ?? item.text
    }
}
