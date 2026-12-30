import EditorIntelligence
import Foundation

/// Deletes a class, method, or field when it has no usages outside its declaration.
enum JavaSafeDelete {
    static let title = "Safe Delete"

    // MARK: - Availability

    static func isAvailable(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> Bool {
        await resolveDeletable(
            source: source, caretOffset: caretOffset, url: url, environment: environment, index: index
        ) != nil
    }

    // MARK: - Plan

    static func plan(
        source: String, caretOffset: Int, url: URL,
        index: JavaIndex, candidates: any JavaUsageCandidateSource, roots: [URL],
        environment: JavaReferenceEnvironment, isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let target = await resolveDeletable(
            source: source, caretOffset: caretOffset, url: url, environment: environment, index: index
        ) else {
            return blocked("Place the caret on a class, method, or field to delete.")
        }

        if isReadOnly(target.declaringURL) {
            return blocked("\(target.displayName) is declared in generated code and cannot be deleted.")
        }
        guard let text = await environment.text(of: target.declaringURL), let tree = JavaSyntaxParser().parse(text) else {
            return blocked("Could not read \(target.declaringURL.lastPathComponent).")
        }
        guard let declaration = declaration(of: target.symbolID, in: tree) else {
            return blocked("Could not locate the declaration to delete.")
        }
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: target.declaringURL)
        let check = JavaSafeDeleteCheck(index: index, tree: tree, fileStubs: fileStubs)
        if let reason = await check.reason(toKeep: declaration, name: target.displayName, symbolID: target.symbolID) {
            return blocked(reason)
        }

        // References from inside the declaration go with it.
        let usages = await collectUsages(
            target: target, documentURL: url, candidates: candidates, roots: roots, environment: environment
        )
        let external = usages.filter { usage in
            usage.kind != .declaration && !(JavaNavigationText.sameFile(usage.url, target.declaringURL)
                && declaration.byteRange.contains(usage.byteRange.lowerBound))
        }
        if !external.isEmpty {
            let files = Set(external.map { $0.url.lastPathComponent }).sorted().joined(separator: ", ")
            return blocked("\(external.count) usage\(external.count == 1 ? "" : "s") in \(files) block safe delete.")
        }

        var plan = WorkspaceEditPlan(title: title)
        let topLevelTypes = tree.rootNode.namedChildren.filter { typeDeclarations.contains($0.type) }
        if case .topLevelType = target.kind, topLevelTypes.count == 1 {
            plan.fileDeletions = [target.declaringURL]
            if hasMainMethod(declaration) {
                plan.warnings.append("\(target.displayName) has a main method; run configurations that launch it will fail.")
            }
            return plan
        }
        let range = removalRange(of: declaration, symbolID: target.symbolID, in: text)
        let bytes = Array(text.utf8)
        plan.entries = [JavaRefactoringText.planEntry(
            url: target.declaringURL, byteRange: range, oldText: String(decoding: bytes[range], as: UTF8.self),
            newText: "", source: text, description: "Delete declaration"
        )]
        return plan
    }

    // MARK: - Target resolution

    private enum TargetKind {
        case topLevelType
        case member
    }

    private struct DeletableTarget {
        let kind: TargetKind
        let symbolID: JavaSymbolID
        let declaringURL: URL
        let displayName: String
    }

    private static func resolveDeletable(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> DeletableTarget? {
        guard var id = await JavaSymbolIdentity.symbolID(
            at: caretOffset, in: source, url: url, environment: environment
        ) else { return nil }
        guard let tokenRange = JavaRefactoringText.identifierToken(atUTF16Offset: caretOffset, in: source)?.0.byteRange else { return nil }
        let name = JavaRenameProvider.text(of: tokenRange, in: source)

        switch id {
        case .constructor(let declaringClass, _):
            id = .type(qualifiedName: declaringClass)
            guard name == String(declaringClass.split(separator: ".").last ?? "") else { return nil }
            guard let stub = await index.classStub(qualifiedName: declaringClass) else { return nil }
            guard case .source(let file, _) = stub.origin else { return nil }
            let kind: TargetKind = stub.outerQualifiedName == nil ? .topLevelType : .member
            return DeletableTarget(
                kind: kind, symbolID: .type(qualifiedName: declaringClass),
                declaringURL: file.standardizedFileURL, displayName: stub.simpleName
            )
        case .type(let qualifiedName):
            guard name == String(qualifiedName.split(separator: ".").last ?? "") else { return nil }
            guard let stub = await index.classStub(qualifiedName: qualifiedName) else { return nil }
            guard case .source(let file, _) = stub.origin else { return nil }
            let kind: TargetKind = stub.outerQualifiedName == nil ? .topLevelType : .member
            return DeletableTarget(
                kind: kind, symbolID: .type(qualifiedName: qualifiedName),
                declaringURL: file.standardizedFileURL, displayName: stub.simpleName
            )
        case .method(let declaringClass, let methodName, _):
            guard id.simpleName == name else { return nil }
            guard let stub = await index.classStub(qualifiedName: declaringClass),
                  case .source(let file, _) = stub.origin else { return nil }
            return DeletableTarget(
                kind: .member, symbolID: id, declaringURL: file.standardizedFileURL, displayName: methodName
            )
        case .field(let declaringClass, let fieldName):
            guard id.simpleName == name else { return nil }
            guard let stub = await index.classStub(qualifiedName: declaringClass),
                  case .source(let file, _) = stub.origin else { return nil }
            return DeletableTarget(
                kind: .member, symbolID: id, declaringURL: file.standardizedFileURL, displayName: fieldName
            )
        default:
            return nil
        }
    }

    // MARK: - Usages

    private static func collectUsages(
        target: DeletableTarget, documentURL: URL,
        candidates: any JavaUsageCandidateSource, roots: [URL], environment: JavaReferenceEnvironment
    ) async -> [JavaUsage] {
        let searchRoots = roots.isEmpty ? [target.declaringURL.deletingLastPathComponent()] : roots
        if case .local = target.symbolID {
            return []
        }
        var targets = [target.symbolID]
        if case .method = target.symbolID {
            targets = await JavaMethodFamily.symbolIDs(of: target.symbolID, index: environment.index)
        }
        var seen = Set<String>()
        var all: [JavaUsage] = []
        for symbol in targets {
            let found = await JavaUsageSearch.collect(
                symbol, candidates: candidates, roots: searchRoots, environment: environment, includeDeclarations: true
            )
            for usage in found where seen.insert("\(usage.url.path):\(usage.byteRange.lowerBound)").inserted {
                all.append(usage)
            }
        }
        if let text = await environment.text(of: target.declaringURL) {
            let local = await JavaFileUsageResolver.usages(
                of: target.symbolID, source: text, url: target.declaringURL, environment: environment
            )
            for usage in local where seen.insert("\(usage.url.path):\(usage.byteRange.lowerBound)").inserted {
                all.append(usage)
            }
        }
        if target.declaringURL.standardizedFileURL != documentURL.standardizedFileURL,
           let text = await environment.text(of: documentURL) {
            let local = await JavaFileUsageResolver.usages(
                of: target.symbolID, source: text, url: documentURL, environment: environment
            )
            for usage in local where seen.insert("\(usage.url.path):\(usage.byteRange.lowerBound)").inserted {
                all.append(usage)
            }
        }
        return all
    }

    // MARK: - Declaration

    private static let typeDeclarations: Set<String> = [
        "class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"
    ]

    private static func declaration(of symbolID: JavaSymbolID, in tree: JavaSyntaxTree) -> SyntaxNode? {
        let names: [Range<Int>]
        switch symbolID {
        case .type(let qualifiedName):
            names = JavaDeclarationLocator.typeName(qualifiedName: qualifiedName, in: tree).map { [$0] } ?? []
        case let .field(declaringClass, name):
            names = JavaDeclarationLocator.fieldRanges(declaringClass: declaringClass, name: name, in: tree)
        case let .method(declaringClass, name, keys):
            names = JavaDeclarationLocator.methodRanges(
                declaringClass: declaringClass, name: name, parameterKeys: keys, isConstructor: false, in: tree
            )
        case let .constructor(declaringClass, keys):
            names = JavaDeclarationLocator.methodRanges(
                declaringClass: declaringClass, name: String(declaringClass.split(separator: ".").last ?? ""),
                parameterKeys: keys, isConstructor: true, in: tree
            )
        default:
            return nil
        }
        guard names.count == 1, let name = names.first, let parent = tree.node(inByteRange: name).parent else {
            return nil
        }
        if parent.type == "variable_declarator" {
            guard let field = parent.parent, field.type == "field_declaration" || field.type == "constant_declaration" else {
                return nil
            }
            return field
        }
        let members: Set<String> = ["method_declaration", "constructor_declaration", "annotation_type_element_declaration"]
        return members.contains(parent.type) || typeDeclarations.contains(parent.type) ? parent : nil
    }

    private static func hasMainMethod(_ type: SyntaxNode) -> Bool {
        type.child(byFieldName: "body")?.namedChildren.contains { member in
            member.type == "method_declaration" && member.child(byFieldName: "name")?.text == "main"
        } ?? false
    }

    /// The bytes to remove: the declaration with its Javadoc and the whole lines they're on, or one name of a
    /// field declaration that declares several.
    private static func removalRange(of declaration: SyntaxNode, symbolID: JavaSymbolID, in source: String) -> Range<Int> {
        if case .field(_, let name) = symbolID {
            let declarators = declaration.namedChildren(ofType: "variable_declarator")
            if declarators.count > 1, let position = declarators.firstIndex(where: { $0.child(byFieldName: "name")?.text == name }) {
                return position == 0
                    ? declarators[0].startByte..<declarators[1].startByte
                    : declarators[position - 1].endByte..<declarators[position].endByte
            }
        }
        let bytes = Array(source.utf8)
        var first = declaration
        while let previous = first.previousNamedSibling, previous.isExtra, previous.text.hasPrefix("/**"),
              bytes[previous.endByte..<first.startByte].allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) {
            first = previous
        }
        var start = first.startByte
        while start > 0, bytes[start - 1] == 32 || bytes[start - 1] == 9 { start -= 1 }
        var end = declaration.endByte
        while end < bytes.count, bytes[end] == 32 || bytes[end] == 9 || bytes[end] == 13 { end += 1 }
        guard start == 0 || bytes[start - 1] == 10, end == bytes.count || bytes[end] == 10 else {
            return declaration.byteRange
        }
        end = min(end + 1, bytes.count)

        // Don't leave a doubled blank line, or a blank one next to a brace.
        func line(at offset: Int) -> (text: String, next: Int) {
            var newline = offset
            while newline < bytes.count, bytes[newline] != 10 { newline += 1 }
            let text = String(decoding: bytes[offset..<newline], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (text, min(newline + 1, bytes.count))
        }
        var previousStart = max(0, start - 1)
        while previousStart > 0, bytes[previousStart - 1] != 10 { previousStart -= 1 }
        let previous = start > 0 ? line(at: previousStart).text : ""
        let next = end < bytes.count ? line(at: end) : ("", bytes.count)
        if previous.isEmpty || previous.hasSuffix("{"), next.0.isEmpty {
            return start..<next.1
        }
        if previous.isEmpty, start > 0, next.0 == "}" {
            return previousStart..<end
        }
        return start..<end
    }

    // MARK: - Helpers

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}
