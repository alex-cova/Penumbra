import EditorIntelligence
import Foundation

/// Pull Up: moves a method or field from a class to its project superclass, removing it from the
/// subclass. The moved member must keep both its behavior and compilation: private members,
/// overrides, `super` calls, triggering initializers and cross-package visibility rules are
/// checked before anything is planned.
enum JavaPullUp {
    static let title = "Pull Up"

    static func isAvailable(source: String, caretOffset: Int, url: URL, index: JavaIndex) async -> Bool {
        guard let context = JavaMemberRefactoring.member(at: caretOffset, source: source, url: url) else { return false }
        return await target(for: context, index: index) != nil
    }

    private struct Target {
        let context: JavaMemberRefactoring.TypeContext
        let node: SyntaxNode
    }

    private static func target(
        for context: JavaMemberRefactoring.MemberContext, index: JavaIndex
    ) async -> Target? {
        let type = context.type
        guard type.stub.outerQualifiedName == nil else { return nil }
        guard type.stub.kind == .classKind else { return nil }
        guard let superclass = type.stub.superclass else { return nil }
        guard let superName = await JavaMemberRefactoring.resolveTypeName(superclass, context: type.context, index: index),
              let superStub = await index.classStub(qualifiedName: superName),
              superStub.kind == .classKind, superStub.outerQualifiedName == nil,
              case .source(let superURL, _) = superStub.origin else { return nil }
        if superStub.modifiers.contains(.finalFlag) { return nil }
        if superStub.qualifiedName == type.qualifiedName { return nil }
        let superSource: String
        if superURL.standardizedFileURL == type.url {
            superSource = type.source
        } else {
            guard let text = try? String(contentsOf: superURL, encoding: .utf8) else { return nil }
            superSource = text
        }
        guard let tree = JavaSyntaxParser().parse(superSource),
              let superNode = tree.rootNode.namedChildren.first(where: {
                  JavaMemberRefactoring.typeNodeTypes.contains($0.type) && $0.child(byFieldName: "name")?.text == superStub.simpleName
              }),
              let superContext = JavaMemberRefactoring.typeContext(
                  superNode, tree: tree, source: superSource, url: superURL, at: superNode.startByte
              ) else { return nil }
        return Target(context: superContext, node: superNode)
    }

    static func plan(
        source: String, caretOffset: Int, url: URL, index: JavaIndex,
        isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let memberContext = JavaMemberRefactoring.member(at: caretOffset, source: source, url: url) else {
            return blocked("Place the caret on a method or field inside a class that extends another class.")
        }
        guard let target = await target(for: memberContext, index: index) else {
            return blocked("The class must extend a project class with a source file to pull the member into.")
        }
        let member = memberContext.member
        let type = memberContext.type
        let superType = target.context
        if isReadOnly(type.url) { return blocked("\(type.simpleName) is generated code and cannot be changed.") }
        if isReadOnly(superType.url) { return blocked("\(superType.simpleName) is generated code and cannot be changed.") }

        let tokens = JavaMemberRefactoring.modifierTokens(of: member)
        let name = JavaMemberRefactoring.memberNames(of: member).first ?? "?"
        if JavaMemberRefactoring.conflictingMember(with: member, name: name, in: target.node) != nil {
            return blocked("\(superType.simpleName) already declares \(name).")
        }
        let hazards = JavaMemberRefactoring.moveHazards(
            member: member, from: type.node, targetTypeNames: Set(JavaMemberRefactoring.typeParameterNames(of: target.node))
        )
        if !hazards.isEmpty {
            return blocked("\(name) cannot move to \(superType.simpleName): it \(hazards.joined(separator: "; ")).")
        }
        if tokens.contains("abstract"), !superType.stub.modifiers.contains(.abstractFlag) {
            return blocked("An abstract method needs an abstract superclass.")
        }
        if !tokens.contains("public") && !tokens.contains("protected"), superType.packageName != type.packageName {
            return blocked("\(name) is package-private and would not be visible in \(superType.packageName).")
        }
        return await buildPlan(memberContext: memberContext, target: target, index: index)
    }

    private static func buildPlan(
        memberContext: JavaMemberRefactoring.MemberContext, target: Target, index: JavaIndex
    ) async -> WorkspaceEditPlan {
        let member = memberContext.member
        let type = memberContext.type
        let superType = target.context
        let name = JavaMemberRefactoring.memberNames(of: member).first ?? "member"
        var plan = WorkspaceEditPlan(title: title)

        // Imports the moved member's new file needs from its old file's imports.
        if superType.url != type.url, let edits = await importEdits(from: type, to: superType, index: index) {
            if let problem = edits.error { return blocked(problem) }
            plan.entries += edits.entries
        }

        let deletion = JavaMemberRefactoring.deletionEdit(for: memberContext.block, source: type.source)
        let removedText = String(decoding: type.bytes[memberContext.block.startByte..<memberContext.block.endByte], as: UTF8.self)
        plan.entries.append(JavaMemberRefactoring.entry(
            url: type.url, edit: deletion, source: type.source, oldText: removedText,
            description: "Remove \(name) from \(type.simpleName)"
        ))
        guard let insertion = JavaMemberRefactoring.insertionEdit(
            into: target.node, tree: superType.tree, source: superType.source,
            relativeText: memberContext.block.relativeText
        ) else { return blocked("Could not find the body of \(superType.simpleName).") }
        plan.entries.append(JavaMemberRefactoring.entry(
            url: superType.url, edit: insertion, source: superType.source, oldText: "",
            description: "Add \(name) to \(superType.simpleName)"
        ))
        plan.entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        return plan
    }

    struct ImportResult {
        let entries: [WorkspaceEditPlanEntry]
        let error: String?
    }

    /// Inserts the imports of `from`'s file that `to`'s file lacks, refusing a simple-name clash.
    static func importEdits(
        from fromType: JavaMemberRefactoring.TypeContext, to toType: JavaMemberRefactoring.TypeContext, index: JavaIndex
    ) async -> ImportResult? {
        guard toType.url != fromType.url else { return nil }
        let fromList = JavaImportList(tree: fromType.tree)
        let toList = JavaImportList(tree: toType.tree)
        var toSingles: [String: String] = [:]
        var toStars = Set<String>()
        for entry in toList.entries where !entry.isStatic && !entry.isModule {
            if entry.isOnDemand { toStars.insert(entry.qualifiedName); continue }
            let simple = entry.qualifiedName.split(separator: ".").last.map(String.init) ?? entry.qualifiedName
            toSingles[simple] = entry.qualifiedName
        }
        var lines: [String] = []
        for entry in fromList.entries where !entry.isStatic && !entry.isModule {
            if entry.isOnDemand {
                if !toStars.contains(entry.qualifiedName) {
                    toStars.insert(entry.qualifiedName)
                    lines.append("import \(entry.qualifiedName).*;")
                }
                continue
            }
            let simple = entry.qualifiedName.split(separator: ".").last.map(String.init) ?? entry.qualifiedName
            if let existing = toSingles[simple] {
                if existing != entry.qualifiedName {
                    return ImportResult(entries: [], error: "\(simple) means different types in \(fromType.simpleName) and \(toType.simpleName).")
                }
                continue
            }
            toSingles[simple] = entry.qualifiedName
            lines.append("import \(entry.qualifiedName);")
        }
        guard !lines.isEmpty else { return ImportResult(entries: [], error: nil) }
        let bytes = toType.bytes
        let offset: Int
        if let firstImport = toList.entries.first(where: { !$0.isModule })?.range.lowerBound {
            offset = firstImport
        } else if let packageEnd = toList.packageDeclarationEnd {
            var end = packageEnd
            while end < bytes.count, bytes[end] != 10 { end += 1 }
            if end < bytes.count { end += 1 }
            offset = end
        } else {
            offset = 0
        }
        let range = JavaMemberRefactoring.textRange(for: offset..<offset, in: toType.source)
        var entries: [WorkspaceEditPlanEntry] = []
        let needsLeadingNewline = offset > 0 && bytes[offset - 1] != 10
        let edit = TextEdit(range: range, replacement: (needsLeadingNewline ? "\n" : "") + lines.joined(separator: "\n") + "\n")
        entries.append(JavaMemberRefactoring.entry(
            url: toType.url, edit: edit, source: toType.source, oldText: "", description: "Copy imports"
        ))
        return ImportResult(entries: entries, error: nil)
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}
