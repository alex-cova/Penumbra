import EditorIntelligence
import Foundation

/// Move Members: moves a method or field from one project type to another. It refuses when the
/// move would change what the member means: a member that uses other members of its old type,
/// an override, a `super` call, a target that already declares it, or type parameters the target
/// does not have.
enum JavaMoveMembers {
    static let title = "Move Members"

    static func isAvailable(source: String, caretOffset: Int, url: URL) -> Bool {
        JavaMemberRefactoring.member(at: caretOffset, source: source, url: url) != nil
    }

    static func targetContext(
        named rawName: String, sourceType: JavaMemberRefactoring.TypeContext, url: URL, index: JavaIndex
    ) async -> JavaMemberRefactoring.TypeContext? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        // A type declared in the same file can be named by its simple name even before indexing.
        if let tree = JavaSyntaxParser().parse(sourceType.source),
           let node = allTypes(in: tree.rootNode).first(where: { $0.child(byFieldName: "name")?.text == name && nodeIsTopLevel($0) }),
           let context = JavaMemberRefactoring.typeContext(
               node, tree: tree, source: sourceType.source, url: url, at: node.startByte
           ), context.qualifiedName != sourceType.qualifiedName {
            return context
        }
        var matches: [JavaClassStub] = []
        if name.contains(".") {
            if let stub = await index.classStub(qualifiedName: name) { matches = [stub] }
        } else {
            matches = await index.classes(simpleName: name, limit: 16).filter {
                $0.outerQualifiedName == nil && $0.qualifiedName != sourceType.qualifiedName
            }
        }
        let sources = matches.filter { if case .source = $0.origin { return true } else { return false } }
        let samePackage = sources.filter { $0.packageName == sourceType.packageName }
        let chosen = samePackage.count == 1 ? samePackage[0] : (sources.count == 1 ? sources[0] : nil)
        guard let stub = chosen, case .source(let targetURL, _) = stub.origin else { return nil }
        let source: String
        if targetURL.standardizedFileURL == sourceType.url {
            source = sourceType.source
        } else {
            guard let text = try? String(contentsOf: targetURL, encoding: .utf8) else { return nil }
            source = text
        }
        guard let tree = JavaSyntaxParser().parse(source),
              let node = tree.rootNode.namedChildren.first(where: {
                  JavaMemberRefactoring.typeNodeTypes.contains($0.type) && $0.child(byFieldName: "name")?.text == stub.simpleName
              }) else { return nil }
        return JavaMemberRefactoring.typeContext(node, tree: tree, source: source, url: targetURL, at: node.startByte)
    }

    private static func allTypes(in node: SyntaxNode) -> [SyntaxNode] {
        var result: [SyntaxNode] = []
        var stack = [node]
        while let next = stack.popLast() {
            if JavaMemberRefactoring.typeNodeTypes.contains(next.type) { result.append(next) }
            stack.append(contentsOf: next.children)
        }
        return result
    }

    private static func nodeIsTopLevel(_ node: SyntaxNode) -> Bool {
        node.parent?.type == "program"
    }

    static func plan(
        source: String, caretOffset: Int, url: URL, targetName: String, index: JavaIndex,
        environment: JavaReferenceEnvironment,
        isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let memberContext = JavaMemberRefactoring.member(at: caretOffset, source: source, url: url) else {
            return blocked("Place the caret on a method or field to move.")
        }
        let type = memberContext.type
        guard type.stub.outerQualifiedName == nil else { return blocked("Move Members works on top-level types.") }
        guard let target = await targetContext(named: targetName, sourceType: type, url: url, index: index) else {
            return blocked("Could not find a unique project class named \(targetName.isEmpty ? "(empty)" : targetName).")
        }
        guard target.qualifiedName != type.qualifiedName else { return blocked("Choose a type other than \(type.simpleName).") }
        if isReadOnly(type.url) { return blocked("\(type.simpleName) is generated code and cannot be changed.") }
        if isReadOnly(target.url) { return blocked("\(target.simpleName) is generated code and cannot be changed.") }
        let member = memberContext.member
        let name = JavaMemberRefactoring.memberNames(of: member).first ?? "member"
        if JavaMemberRefactoring.conflictingMember(with: member, name: name, in: target.node) != nil {
            return blocked("\(target.simpleName) already declares \(name).")
        }
        let hazards = JavaMemberRefactoring.moveHazards(
            member: member, from: type.node, targetTypeNames: Set(JavaMemberRefactoring.typeParameterNames(of: target.node))
        )
        if !hazards.isEmpty {
            return blocked("\(name) cannot move to \(target.simpleName): it \(hazards.joined(separator: "; ")).")
        }
        // The moved member must not depend on other instance state of its old type.
        let used = JavaMemberRefactoring.identifiers(in: member.text)
        let siblings = type.node.child(byFieldName: "body")?.namedChildren.filter {
            ($0.type == "method_declaration" || $0.type == "field_declaration") && $0.byteRange != member.byteRange
        } ?? []
        let siblingNames = Set(siblings.flatMap(JavaMemberRefactoring.memberNames(of:)))
        let dependencies = used.intersection(siblingNames)
        if !dependencies.isEmpty {
            return blocked("\(name) uses \(dependencies.sorted().joined(separator: ", ")) in \(type.simpleName); move those together or inline them.")
        }
        let tokens = JavaMemberRefactoring.modifierTokens(of: member)
        if !tokens.contains("public") && !tokens.contains("protected"), target.packageName != type.packageName {
            return blocked("\(name) is package-private and would not be visible in \(target.packageName).")
        }
        guard let insertion = JavaMemberRefactoring.insertionEdit(
            into: target.node, tree: target.tree, source: target.source,
            relativeText: memberContext.block.relativeText
        ) else { return blocked("Could not find the body of \(target.simpleName).") }

        var plan = WorkspaceEditPlan(title: title)
        if target.url != type.url, let imports = await JavaPullUp.importEdits(from: type, to: target, index: index) {
            if let problem = imports.error { return blocked(problem) }
            plan.entries += imports.entries
        }
        plan.entries.append(JavaMemberRefactoring.entry(
            url: target.url, edit: insertion, source: target.source, oldText: "",
            description: "Add \(name) to \(target.simpleName)"
        ))
        let removal = JavaMemberRefactoring.deletionEdit(for: memberContext.block, source: type.source)
        let removedText = String(decoding: type.bytes[memberContext.block.startByte..<memberContext.block.endByte], as: UTF8.self)
        plan.entries.append(JavaMemberRefactoring.entry(
            url: type.url, edit: removal, source: type.source, oldText: removedText,
            description: "Remove \(name) from \(type.simpleName)"
        ))
        plan.entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        return plan
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}
