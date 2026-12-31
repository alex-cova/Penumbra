import EditorIntelligence
import Foundation

/// Push Down: moves a method or field from an abstract class (or interface) into each direct
/// project subclass. Conservative by design: it refuses when a moved member has external uses,
/// overrides, private dependencies or conflicting declarations in a subclass.
enum JavaPushDown {
    static let title = "Push Down"

    struct Subclass {
        let context: JavaMemberRefactoring.TypeContext
        let node: SyntaxNode
    }

    private static func subclasses(
        of type: JavaMemberRefactoring.TypeContext, index: JavaIndex
    ) async -> [Subclass] {
        let direct = await JavaInheritors.directSubtypes(of: type.qualifiedName, index: index)
        var result: [Subclass] = []
        for stub in direct {
            guard stub.outerQualifiedName == nil, case .source(let url, _) = stub.origin else { return [] }
            let source: String
            if url.standardizedFileURL == type.url {
                source = type.source
            } else {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
                source = text
            }
            guard let tree = JavaSyntaxParser().parse(source),
                  let node = tree.rootNode.namedChildren.first(where: {
                      JavaMemberRefactoring.typeNodeTypes.contains($0.type) && $0.child(byFieldName: "name")?.text == stub.simpleName
                  }),
                  let context = JavaMemberRefactoring.typeContext(
                      node, tree: tree, source: source, url: url, at: node.startByte
                  ) else { return [] }
            result.append(Subclass(context: context, node: node))
        }
        return result.sorted { $0.context.qualifiedName < $1.context.qualifiedName }
    }

    static func isAvailable(source: String, caretOffset: Int, url: URL, index: JavaIndex) async -> Bool {
        guard let member = JavaMemberRefactoring.member(at: caretOffset, source: source, url: url) else { return false }
        guard member.type.stub.modifiers.contains(.abstractFlag), member.type.stub.kind == .classKind else {
            return false
        }
        return !(await subclasses(of: member.type, index: index)).isEmpty
    }

    static func plan(
        source: String, caretOffset: Int, url: URL, index: JavaIndex,
        environment: JavaReferenceEnvironment, roots: [URL],
        isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let memberContext = JavaMemberRefactoring.member(at: caretOffset, source: source, url: url) else {
            return blocked("Place the caret on a method or field of an abstract class.")
        }
        let type = memberContext.type
        guard type.stub.outerQualifiedName == nil, type.stub.kind == .classKind,
              type.stub.modifiers.contains(.abstractFlag) else {
            return blocked("The declaring class must be abstract and top-level.")
        }
        if isReadOnly(type.url) { return blocked("\(type.simpleName) is generated code and cannot be changed.") }
        let targets = await subclasses(of: type, index: index)
        if targets.isEmpty { return blocked("\(type.simpleName) has no direct project subclass to push the member into.") }
        let member = memberContext.member
        let name = JavaMemberRefactoring.memberNames(of: member).first ?? "member"
        if JavaMemberRefactoring.modifierTokens(of: member).contains("abstract") {
            return blocked("An abstract method stays in \(type.simpleName); implement it in a subclass instead.")
        }
        for target in targets {
            if isReadOnly(target.context.url) {
                return blocked("\(target.context.simpleName) is generated code and cannot be changed.")
            }
            if JavaMemberRefactoring.conflictingMember(with: member, name: name, in: target.node) != nil {
                return blocked("\(target.context.simpleName) already declares \(name).")
            }
            let hazards = JavaMemberRefactoring.moveHazards(
                member: member, from: type.node, targetTypeNames: Set(JavaMemberRefactoring.typeParameterNames(of: target.node))
            )
            if !hazards.isEmpty {
                return blocked("\(name) cannot move to \(target.context.simpleName): it \(hazards.joined(separator: "; ")).")
            }
            let tokens = JavaMemberRefactoring.modifierTokens(of: member)
            if !tokens.contains("public") && !tokens.contains("protected"),
               target.context.packageName != type.packageName {
                return blocked("\(name) is package-private and would not be visible in \(target.context.packageName).")
            }
        }

        // Every existing use must be inside one of the receiving subclasses.
        let provider = JavaFindUsagesProvider(index: index, indexPaths: JavaIndexPaths(root: environment.cacheRoot))
        await provider.setProjectRoots(roots)
        await provider.setOpenBufferLookup(environment.openBuffer)
        let usages = await provider.findUsages(source: source, url: url, utf16Offset: caretOffset)
        let allowed = targets.map(\.node.byteRange)
        for usage in usages {
            let inside = usage.url.standardizedFileURL == type.url
                ? allowed.contains { $0.contains(usage.byteRange.lowerBound) }
                : targets.contains { $0.context.url == usage.url.standardizedFileURL && $0.node.byteRange.contains(usage.byteRange.lowerBound) }
            if !inside {
                return blocked("\(name) is used in \(usage.url.lastPathComponent):\(usage.line + 1), outside the subclasses it would move to.")
            }
        }

        var plan = WorkspaceEditPlan(title: title)
        var seen = Set<String>()
        func append(_ entry: WorkspaceEditPlanEntry) {
            guard seen.insert("\(entry.url.path):\(entry.range.start.utf16Offset):\(entry.range.end.utf16Offset):\(entry.newText)").inserted else { return }
            plan.entries.append(entry)
        }
        for target in targets {
            if target.context.url != type.url, let imports = await JavaPullUp.importEdits(from: type, to: target.context, index: index) {
                if let problem = imports.error { return blocked(problem) }
                imports.entries.forEach(append)
            }
            guard let insertion = JavaMemberRefactoring.insertionEdit(
                into: target.node, tree: target.context.tree, source: target.context.source,
                relativeText: memberContext.block.relativeText
            ) else { return blocked("Could not find the body of \(target.context.simpleName).") }
            append(JavaMemberRefactoring.entry(
                url: target.context.url, edit: insertion, source: target.context.source, oldText: "",
                description: "Add \(name) to \(target.context.simpleName)"
            ))
        }
        let removal = JavaMemberRefactoring.deletionEdit(for: memberContext.block, source: type.source)
        let removedText = String(decoding: type.bytes[memberContext.block.startByte..<memberContext.block.endByte], as: UTF8.self)
        append(JavaMemberRefactoring.entry(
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
