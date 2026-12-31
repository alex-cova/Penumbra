import EditorIntelligence
import Foundation

/// Extract Superclass: creates
/// `abstract class Super<T> extends Existing { … }` beside a class, moves its non-private
/// instance methods and fields into it, and makes the class extend it. Private and static members
/// stay behind; a moved member may not depend on them, because the new superclass cannot reach
/// its subclass's members.
enum JavaExtractSuperclass {
    static let title = "Extract Superclass"

    struct Request: Sendable {
        let superName: String
    }

    private struct MovableMember {
        let node: SyntaxNode
        let block: JavaMemberRefactoring.MemberBlock
        let names: [String]
    }

    private static func classContext(
        source: String, caretOffset: Int, url: URL
    ) -> JavaMemberRefactoring.TypeContext? {
        guard let tree = JavaSyntaxParser().parse(source) else { return nil }
        let leaf = tree.node(atByteOffset: caretOffset)
        var current: SyntaxNode? = leaf
        while let node = current {
            if node.type == "class_declaration", node.parent?.type == "program" {
                return JavaMemberRefactoring.typeContext(node, tree: tree, source: source, url: url, at: node.startByte)
            }
            if JavaMemberRefactoring.typeNodeTypes.contains(node.type), node.parent?.type == "program" { return nil }
            current = node.parent
        }
        return nil
    }

    private static func movableMembers(of type: JavaMemberRefactoring.TypeContext) -> [MovableMember] {
        guard let body = type.node.child(byFieldName: "body") else { return [] }
        var result: [MovableMember] = []
        for member in body.namedChildren where member.type == "method_declaration" || member.type == "field_declaration" {
            let tokens = JavaMemberRefactoring.modifierTokens(of: member)
            if tokens.contains("private") || tokens.contains("static") { continue }
            guard let block = JavaMemberRefactoring.block(for: member, tree: type.tree, source: type.source) else { continue }
            result.append(MovableMember(
                node: member, block: block, names: JavaMemberRefactoring.memberNames(of: member)
            ))
        }
        return result
    }

    static func options(
        source: String, caretOffset: Int, url: URL, index: JavaIndex
    ) async -> (className: String, packageName: String)? {
        guard let type = classContext(source: source, caretOffset: caretOffset, url: url),
              type.stub.kind == .classKind, !movableMembers(of: type).isEmpty else { return nil }
        return (type.simpleName, type.packageName)
    }

    static func plan(
        source: String, caretOffset: Int, url: URL, request: Request, index: JavaIndex,
        isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let type = classContext(source: source, caretOffset: caretOffset, url: url) else {
            return blocked("Place the caret on the name of a top-level class.")
        }
        guard type.stub.kind == .classKind else { return blocked("Only a class can have a superclass.") }
        if isReadOnly(type.url) { return blocked("\(type.simpleName) is generated code and cannot be changed.") }
        let superName = request.superName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = RenameTarget.validateIdentifier(superName) { return blocked(problem) }
        if superName == type.simpleName { return blocked("The superclass needs a name other than the class's.") }
        let targetQualified = type.packageName.isEmpty ? superName : "\(type.packageName).\(superName)"
        if await index.classStub(qualifiedName: targetQualified) != nil {
            return blocked("A type named \(superName) already exists in \(type.packageName.isEmpty ? "the default package" : "package \(type.packageName)").")
        }
        let root = JavaMoveClass.sourceRoot(of: type.url, packageName: type.packageName).standardizedFileURL
        let newURL = JavaMoveClass.targetFileURL(root: root, targetPackage: type.packageName, simpleName: superName)
        if FileManager.default.fileExists(atPath: newURL.path) {
            return blocked("\(newURL.lastPathComponent) already exists at the destination.")
        }

        let members = movableMembers(of: type)
        if members.isEmpty { return blocked("There are no non-private instance members to move.") }
        let movedNames = Set(members.flatMap(\.names))
        let movedNodeRanges = Set(members.map { $0.node.byteRange })
        let body = type.node.child(byFieldName: "body")
        let remainingNames = Set((body?.namedChildren ?? []).filter {
            ($0.type == "method_declaration" || $0.type == "field_declaration") && !movedNodeRanges.contains($0.byteRange)
        }.flatMap(JavaMemberRefactoring.memberNames(of:)))
        let nestedTypeNames = Set((body?.namedChildren ?? []).filter {
            JavaMemberRefactoring.typeNodeTypes.contains($0.type)
        }.compactMap { $0.child(byFieldName: "name")?.text })
        let forbidden = remainingNames.union(nestedTypeNames)
        for member in members {
            let used = JavaMemberRefactoring.identifiers(in: member.node.text)
            let dependencies = used.intersection(forbidden)
            if !dependencies.isEmpty {
                return blocked("\(member.names.first ?? "member") uses private or static member\(dependencies.count == 1 ? "" : "s") \(dependencies.sorted().joined(separator: ", ")) that stay behind.")
            }
            if used.contains(type.simpleName) {
                return blocked("\(member.names.first ?? "member") refers to \(type.simpleName) itself; move it by hand first.")
            }
        }

        // Moving an existing superclass onto the new superclass keeps the chain; the new class
        // then needs an accessible no-argument constructor of that old superclass.
        var existingExtends = ""
        let superclassNode = type.node.child(byFieldName: "superclass")
        if let superclassNode {
            let raw = superclassNode.text.trimmingCharacters(in: .whitespacesAndNewlines)
            existingExtends = raw.hasPrefix("extends") ? raw : "extends \(raw)"
            if let superclassRef = type.stub.superclass,
               let superName = await JavaMemberRefactoring.resolveTypeName(superclassRef, context: type.context, index: index),
               let stub = await index.classStub(qualifiedName: superName),
               !stub.constructorsHaveNoArgument {
                return blocked("\(stub.simpleName) has no no-argument constructor the new superclass could call.")
            }
        }

        let typeParametersText = JavaMemberRefactoring.typeParametersText(of: type.node)
        let typeParameterNames = JavaMemberRefactoring.typeParameterNames(of: type.node)
        let superType = typeParameterNames.isEmpty ? superName : "\(superName)<\(typeParameterNames.joined(separator: ", "))>"

        var lines: [String] = []
        if !type.packageName.isEmpty { lines.append("package \(type.packageName);"); lines.append("") }
        let importList = JavaImportList(tree: type.tree)
        if !importList.entries.isEmpty {
            for entry in importList.entries {
                if entry.isModule { continue }
                let staticPrefix = entry.isStatic ? "static " : ""
                let wildcard = entry.isOnDemand ? ".*" : ""
                lines.append("import \(staticPrefix)\(entry.qualifiedName)\(wildcard);")
            }
            lines.append("")
        }
        let visibility = type.stub.modifiers.contains(.publicFlag) ? "public " : ""
        var header = "\(visibility)abstract class \(superName)"
        if !typeParametersText.isEmpty { header += typeParametersText }
        if !existingExtends.isEmpty { header += " " + existingExtends }
        lines.append(header + " {")
        let bodyText = members.map { "    " + $0.block.relativeLines.joined(separator: "\n    ") }.joined(separator: "\n\n")
        lines.append(bodyText)
        lines.append("}")
        let superSource = lines.joined(separator: "\n") + "\n"

        var plan = WorkspaceEditPlan(title: title)
        plan.fileCreations = [(newURL, superSource)]

        // The class header now extends the new superclass instead of its old one.
        if let superclassNode {
            let oldText = superclassNode.text
            let entry = JavaRefactoringText.planEntry(
                url: type.url, byteRange: superclassNode.byteRange, oldText: oldText,
                newText: "extends \(superType)", source: type.source, description: "Extend \(superName)"
            )
            plan.entries.append(entry)
        } else if let anchor = type.node.firstNamedChild(ofType: "type_parameters") ?? type.node.child(byFieldName: "name") {
            let entry = JavaRefactoringText.planEntry(
                url: type.url, byteRange: anchor.endByte..<anchor.endByte, oldText: "",
                newText: " extends \(superType)", source: type.source, description: "Extend \(superName)"
            )
            plan.entries.append(entry)
        }
        for member in members {
            let oldText = String(decoding: type.bytes[member.block.startByte..<member.block.endByte], as: UTF8.self)
            plan.entries.append(JavaRefactoringText.planEntry(
                url: type.url, byteRange: member.block.startByte..<member.block.endByte, oldText: oldText,
                newText: "", source: type.source, description: "Move \(member.names.first ?? "member") to \(superName)"
            ))
        }
        plan.entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        return plan
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}

private extension JavaClassStub {
    /// A class without declared constructors has the implicit no-argument constructor; one with
    /// constructors needs a declared zero-parameter one for a new subclass to call.
    var constructorsHaveNoArgument: Bool {
        let constructors = methods.filter(\.isConstructor)
        return constructors.isEmpty || constructors.contains { $0.parameters.isEmpty }
    }
}
