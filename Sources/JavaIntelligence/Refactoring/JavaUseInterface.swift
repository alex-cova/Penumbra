import EditorIntelligence
import Foundation

/// "Use interface where possible", the second half of Extract Interface: a local variable, a parameter or a private
/// field declared with the class is retyped to the new interface when every use of it still compiles: a call to a
/// method the interface has (or one of `Object`'s), `==`/`!=`, `instanceof`, or an assignment to it. Anything else
/// (passing it on, returning it, `.field`, a cast, a method the interface left out) keeps the declaration as it is,
/// and so do return types and fields other classes can see, because other code may depend on their type.
///
/// A parameter is also kept when its method overrides or is overridden (the family must change together), and when
/// the method is one of those handed to the interface (its signature must stay what the interface says).
enum JavaUseInterface {
    struct Context {
        let classQualifiedName: String
        let classSimpleName: String
        let interfaceName: String
        let interfaceQualifiedName: String
        let interfaceStub: JavaClassStub
        /// `name/arity` of each method in the interface.
        let selectedCalls: Set<String>
        /// Every method the class declares, `name` to its arities, whether or not it is in the interface.
        let classMethodNames: [String: Set<Int>]
        let selectedMethodNames: Set<String>
        /// Start bytes (in the class's file) of the declarations that became interface methods.
        let extractedDeclarations: Set<Int>
        let classFile: URL
    }

    struct Result {
        var entries: [WorkspaceEditPlanEntry] = []
        /// Declarations that now use the interface.
        var converted = 0
        /// Declarations that use a member the interface lacks, so they stay.
        var kept = 0
    }

    private enum SiteKind { case local, field, parameter }

    private struct Site {
        let kind: SiteKind
        let holder: SyntaxNode
        let names: [SyntaxNode]
    }

    /// Methods every type has, callable through any interface.
    private static let objectCalls: Set<String> = [
        "toString/0", "hashCode/0", "equals/1", "getClass/0", "notify/0", "notifyAll/0", "wait/0", "wait/1", "wait/2"
    ]

    static func entries(
        context: Context, files: [URL], classImport: JavaImportInserter.Decision,
        index: JavaIndex, environment: JavaReferenceEnvironment, isReadOnly: @Sendable (URL) -> Bool
    ) async -> Result {
        var result = Result()
        for file in files {
            if Task.isCancelled { break }
            guard !isReadOnly(file),
                  let text = await JavaMoveClass.readText(of: file, environment: environment),
                  text.contains(context.classSimpleName),
                  let tree = JavaSyntaxParser().parse(text) else { continue }
            let usages = await JavaFileUsageResolver.usages(
                of: .type(qualifiedName: context.classQualifiedName), source: text, url: file, environment: environment
            )
            var fileEntries: [WorkspaceEditPlanEntry] = []
            var seen = Set<Int>()
            var replacement: String?
            var importDecision: JavaImportInserter.Decision = .none
            for usage in usages where usage.kind == .typeReference && usage.confidence == .exact {
                let node = tree.node(atByteOffset: usage.byteRange.lowerBound)
                guard node.byteRange == usage.byteRange, node.type == "type_identifier",
                      let site = site(of: node), seen.insert(node.startByte).inserted else { continue }
                guard await isSafe(site, context: context, file: file, text: text, tree: tree, index: index, environment: environment) else {
                    result.kept += 1
                    continue
                }
                if replacement == nil {
                    importDecision = JavaImportInserter(
                        text: text, bytes: Array(text.utf8), tree: tree, fileStubs: JavaSourceStubBuilder.build(tree: tree, url: file)
                    ).decision(for: context.interfaceStub)
                    replacement = importDecision == .useQualifiedName ? context.interfaceQualifiedName : context.interfaceName
                }
                result.converted += 1
                fileEntries.append(JavaRefactoringText.planEntry(
                    url: file, byteRange: node.byteRange, oldText: context.classSimpleName, newText: replacement ?? context.interfaceName,
                    source: text, description: "use \(context.interfaceName)"
                ))
            }
            guard !fileEntries.isEmpty else { continue }
            if case .addImport(let edit) = importDecision {
                fileEntries.append(JavaExtractInterface.importEntry(edit, url: file, text: text, name: context.interfaceQualifiedName))
            }
            result.entries += fileEntries
        }
        return result
    }

    // MARK: - Where a class is the declared type

    /// The variable declaration a `type_identifier` is the declared type of, when it is one this pass can retype.
    private static func site(of node: SyntaxNode) -> Site? {
        var typeNode = node
        if let parent = node.parent, parent.type == "generic_type", parent.namedChild(at: 0)?.byteRange == node.byteRange {
            typeNode = parent
        }
        guard let holder = typeNode.parent, holder.child(byFieldName: "type")?.byteRange == typeNode.byteRange else { return nil }
        switch holder.type {
        case "local_variable_declaration", "field_declaration":
            let declarators = holder.namedChildren(ofType: "variable_declarator")
            guard !declarators.isEmpty, declarators.allSatisfy({ $0.child(byFieldName: "dimensions") == nil }) else { return nil }
            let names = declarators.compactMap { $0.child(byFieldName: "name") }
            guard names.count == declarators.count else { return nil }
            if holder.type == "field_declaration" {
                let isPrivate = holder.firstNamedChild(ofType: "modifiers")?.children.contains { $0.type == "private" } ?? false
                guard isPrivate else { return nil }
                return Site(kind: .field, holder: holder, names: names)
            }
            return Site(kind: .local, holder: holder, names: names)
        case "formal_parameter":
            guard holder.child(byFieldName: "dimensions") == nil, let name = holder.child(byFieldName: "name"),
                  let owner = holder.parent?.parent, owner.type == "method_declaration" || owner.type == "constructor_declaration"
            else { return nil }
            return Site(kind: .parameter, holder: holder, names: [name])
        case "enhanced_for_statement":
            guard let name = holder.child(byFieldName: "name") else { return nil }
            return Site(kind: .local, holder: holder, names: [name])
        default:
            return nil
        }
    }

    // MARK: - Whether every use still compiles

    private static func isSafe(
        _ site: Site, context: Context, file: URL, text: String, tree: JavaSyntaxTree,
        index: JavaIndex, environment: JavaReferenceEnvironment
    ) async -> Bool {
        if site.kind == .parameter, let method = site.holder.parent?.parent, method.type == "method_declaration" {
            if file.standardizedFileURL == context.classFile.standardizedFileURL, context.extractedDeclarations.contains(method.startByte) {
                return false
            }
            if hasOverride(method) { return false }
            if let nameNode = method.child(byFieldName: "name"),
               let id = await JavaSymbolIdentity.symbolID(
                at: JavaNavigationText.utf16Offset(forByte: nameNode.startByte, in: text), in: text, url: file, environment: environment
               ), case .method = id,
               await JavaMethodFamily.members(of: id, index: index).count > 1 {
                return false
            }
        }
        for name in site.names {
            guard await usesAreSafe(of: name, context: context, file: file, text: text, tree: tree, environment: environment) else {
                return false
            }
        }
        return true
    }

    private static func hasOverride(_ method: SyntaxNode) -> Bool {
        (method.firstNamedChild(ofType: "modifiers")?.children ?? []).contains {
            ($0.type == "marker_annotation" || $0.type == "annotation") && $0.text.trimmingCharacters(in: .whitespaces) == "@Override"
        }
    }

    private static func usesAreSafe(
        of name: SyntaxNode, context: Context, file: URL, text: String, tree: JavaSyntaxTree, environment: JavaReferenceEnvironment
    ) async -> Bool {
        let offset = JavaNavigationText.utf16Offset(forByte: name.startByte, in: text)
        guard let id = await JavaSymbolIdentity.symbolID(at: offset, in: text, url: file, environment: environment) else { return false }
        let usages: [JavaUsage]
        switch id {
        case .local:
            usages = JavaLocalUsages.usages(of: id, in: text)
        case .field:
            usages = await JavaFileUsageResolver.usages(of: id, source: text, url: file, environment: environment)
        default:
            return false
        }
        for usage in usages where usage.kind != .declaration {
            guard usage.confidence == .exact else { return false }
            let node = tree.node(atByteOffset: usage.byteRange.lowerBound)
            guard node.byteRange == usage.byteRange, isSafeUse(node, context: context) else { return false }
        }
        return true
    }

    /// Whether the variable named by `node` is used in a way an interface-typed variable allows.
    private static func isSafeUse(_ node: SyntaxNode, context: Context) -> Bool {
        var expression = node
        if let parent = node.parent, parent.type == "field_access", parent.child(byFieldName: "field")?.byteRange == node.byteRange {
            expression = parent
        }
        guard let parent = expression.parent else { return false }
        switch parent.type {
        case "method_invocation":
            guard parent.child(byFieldName: "object")?.byteRange == expression.byteRange,
                  let name = parent.child(byFieldName: "name")?.text else { return false }
            let call = "\(name)/\(JavaSyntaxLists.argumentCount(of: parent))"
            return context.selectedCalls.contains(call) || objectCalls.contains(call)
        case "assignment_expression":
            return parent.child(byFieldName: "left")?.byteRange == expression.byteRange
        case "binary_expression":
            let op = parent.child(byFieldName: "operator")?.text
            return op == "==" || op == "!="
        case "instanceof_expression":
            return parent.child(byFieldName: "left")?.byteRange == expression.byteRange
        case "method_reference":
            guard parent.namedChild(at: 0)?.byteRange == expression.byteRange, parent.namedChildCount > 1,
                  let name = parent.namedChildren.last?.text, let arities = context.classMethodNames[name], !arities.isEmpty
            else { return false }
            return arities.allSatisfy { context.selectedCalls.contains("\(name)/\($0)") }
        default:
            return false
        }
    }
}
