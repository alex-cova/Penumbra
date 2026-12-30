import EditorIntelligence
import Foundation

/// Replaces every call of a private method with its body, only when the program behaves the same
/// afterwards; otherwise the plan says why not. It refuses a value-returning body that does anything
/// besides return, control flow that can't move to the caller, arguments whose evaluation the inlined
/// code would drop, repeat, reorder or make conditional, locals at a call site that would capture the
/// method's fields, and callers it can't rewrite (references, other objects, other classes, frameworks).
enum JavaInlineMethod {
    static func isAvailable(
        source: String, context: RefactoringContext, url: URL, index: JavaIndex, cacheRoot: URL
    ) async -> Bool {
        guard context.selection.additionalRanges.isEmpty,
              let target = await resolveTarget(source: source, context: context, url: url, index: index, cacheRoot: cacheRoot)
        else { return false }
        return target.method.hasModifier("private") && target.method.child(byFieldName: "body") != nil
    }

    static func plan(
        source: String, context: RefactoringContext, url: URL, index: JavaIndex, cacheRoot: URL
    ) async -> WorkspaceEditPlan {
        let title = "Inline Method"
        if !context.selection.additionalRanges.isEmpty {
            return WorkspaceEditPlan(blockingError: "Inline Method works with a single caret or selection.", title: title)
        }
        guard let target = await resolveTarget(
            source: source, context: context, url: url, index: index, cacheRoot: cacheRoot
        ) else {
            return WorkspaceEditPlan(blockingError: "Place the caret on a private method or one of its calls.", title: title)
        }
        do {
            let replacements = try await analyze(target: target, source: source, url: url, index: index, cacheRoot: cacheRoot)
            var entries = replacements.map { replacement in
                JavaRefactoringText.planEntry(
                    url: url, byteRange: replacement.range, oldText: target.tree.text(in: replacement.range),
                    newText: replacement.text, source: source, description: "Inline call"
                )
            }
            let removal = removalRange(of: target.method, tree: target.tree)
            entries.append(JavaRefactoringText.planEntry(
                url: url, byteRange: removal, oldText: target.tree.text(in: removal), newText: "",
                source: source, description: "Remove method"
            ))
            return WorkspaceEditPlan(entries: entries, title: title)
        } catch let refusal as Refusal {
            return WorkspaceEditPlan(blockingError: refusal.reason, title: title)
        } catch {
            return WorkspaceEditPlan(blockingError: "Could not inline this method.", title: title)
        }
    }

    // MARK: - Model

    struct Refusal: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    private struct Target {
        let tree: JavaSyntaxTree
        let methodID: JavaSymbolID
        let method: SyntaxNode
    }

    struct Replacement {
        let range: Range<Int>
        let text: String
    }

    struct Parameter {
        let name: String
        let typeText: String
        let nameRange: Range<Int>
    }

    /// Everything about the method that each call site is checked against.
    struct Method {
        let name: String
        let node: SyntaxNode
        let body: SyntaxNode
        let parameters: [Parameter]
        let returnTypeText: String?
        let typeVariables: Set<String>
        let classBody: Range<Int>
        let className: String
        let isStatic: Bool
    }

    // MARK: - Target

    private static func resolveTarget(
        source: String, context: RefactoringContext, url: URL, index: JavaIndex, cacheRoot: URL
    ) async -> Target? {
        guard let tree = JavaSyntaxParser().parse(source),
              let offset = JavaRefactoringText.caretUTF16Offset(in: context.cursor, source: source) else { return nil }
        let environment = JavaReferenceEnvironment(index: index, cacheRoot: cacheRoot)
        guard let id = await JavaSymbolIdentity.symbolID(at: offset, in: source, url: url, environment: environment),
              case .method(let declaringClass, _, _) = id,
              let method = methodDeclaration(for: id, in: tree),
              let typeDecl = JavaExtractExpression.enclosingTypeDeclaration(for: method),
              enclosingTypeName(typeDecl: typeDecl, tree: tree, url: url) == declaringClass else { return nil }
        return Target(tree: tree, methodID: id, method: method)
    }

    // MARK: - Analysis

    private static func analyze(
        target: Target, source: String, url: URL, index: JavaIndex, cacheRoot: URL
    ) async throws -> [Replacement] {
        let method = try describe(target)
        let environment = JavaReferenceEnvironment(index: index, cacheRoot: cacheRoot)
        let usages = await JavaFileUsageResolver.usages(of: target.methodID, source: source, url: url, environment: environment)
        if usages.contains(where: { $0.kind == .methodReference }) {
            throw Refusal("'\(method.name)' is used as a method reference, which can't be inlined.")
        }
        let calls = usages.filter { $0.kind == .call && JavaNavigationText.sameFile($0.url, url) }
        if calls.isEmpty { throw Refusal("There are no calls to inline.") }
        if calls.contains(where: { $0.confidence == .ambiguous }) {
            throw Refusal("Some calls could not be tied to this overload.")
        }
        let invocations = try calls.map { call -> SyntaxNode in
            guard let invocation = methodInvocation(at: call.byteRange.lowerBound, in: target.tree),
                  invocation.child(byFieldName: "name")?.text == method.name else {
                throw Refusal("A call of '\(method.name)' could not be located.")
            }
            return invocation
        }
        for invocation in invocations where invocations.contains(where: { outer in
            outer.byteRange != invocation.byteRange && outer.startByte <= invocation.startByte && invocation.endByte <= outer.endByte
        }) {
            throw Refusal("Calls of '\(method.name)' nested inside each other can't be inlined at once.")
        }

        let fileStubs = JavaSourceStubBuilder.build(tree: target.tree, url: url)
        var replacements: [Replacement] = []
        for invocation in invocations {
            let arguments = try checkCall(invocation, method: method)
            let site = CallSite(
                invocation: invocation, arguments: arguments,
                visibleLocals: Set(target.tree.visibleLocals(atByteOffset: invocation.startByte).map(\.name))
            )
            if method.returnTypeText == nil {
                replacements.append(try inlineStatements(site, method: method, source: source, url: url, tree: target.tree))
            } else {
                let resolution = JavaCompletionProvider.resolutionContext(
                    in: target.tree, fileStubs: fileStubs, atByteOffset: method.body.startByte
                )
                replacements.append(try await inlineExpression(
                    site, method: method, source: source, url: url, typing: (context: resolution, index: index)
                ))
            }
        }
        return replacements
    }

    /// The method, refused when its own shape already rules inlining out.
    private static func describe(_ target: Target) throws -> Method {
        let node = target.method
        guard case let .method(declaringClass, name, _) = target.methodID else {
            throw Refusal("Only methods can be inlined.")
        }
        let className = String(declaringClass.split(separator: ".").last ?? "")
        let body = try inlinableBody(of: node, name: name, className: className)
        let type = node.child(byFieldName: "type")
        let isVoid = type?.type == "void_type"
        try checkReturns(in: body, isVoid: isVoid, name: name)
        let typeParameters = node.child(byFieldName: "type_parameters")?.namedChildren(ofType: "type_parameter") ?? []
        return Method(
            name: name, node: node, body: body, parameters: try parameters(of: node),
            returnTypeText: isVoid ? nil : type?.text, typeVariables: Set(typeParameters.compactMap { $0.namedChildren.first?.text }),
            classBody: classBodyRange(around: node) ?? node.byteRange,
            className: className, isStatic: node.hasModifier("static")
        )
    }

    private static func inlinableBody(of node: SyntaxNode, name: String, className: String) throws -> SyntaxNode {
        guard node.hasModifier("private") else {
            throw Refusal("Only private methods can be inlined.")
        }
        guard let body = node.child(byFieldName: "body") else {
            throw Refusal("The method has no body.")
        }
        if containsRecursiveCall(to: name, className: className, in: body) {
            throw Refusal("Recursive methods cannot be inlined.")
        }
        if node.hasModifier("synchronized") {
            throw Refusal("'\(name)' is synchronized: inlining it would drop the lock.")
        }
        if let annotation = annotations(of: node).first(where: { !harmlessAnnotations.contains($0) }) {
            throw Refusal("'\(name)' is annotated @\(annotation), so a framework or tool may call it by name.")
        }
        return body
    }

    private static func parameters(of method: SyntaxNode) throws -> [Parameter] {
        guard let list = method.child(byFieldName: "parameters") else {
            throw Refusal("The method has no parameter list.")
        }
        if list.namedChildren.contains(where: { $0.type == "spread_parameter" }) {
            throw Refusal("Varargs methods can't be inlined yet.")
        }
        return list.namedChildren.compactMap { child -> Parameter? in
            guard child.type == "formal_parameter", let nameNode = child.child(byFieldName: "name"),
                  let type = child.child(byFieldName: "type") else {
                return nil
            }
            let dimensions = child.child(byFieldName: "dimensions")?.text ?? ""
            return Parameter(name: nameNode.text, typeText: type.text + dimensions, nameRange: nameNode.byteRange)
        }
    }

    private static func checkReturns(in body: SyntaxNode, isVoid: Bool, name: String) throws {
        let returns = returnStatements(in: body)
        if !isVoid, returns.count > 1 {
            throw Refusal("Methods with multiple return statements cannot be inlined yet.")
        }
        if isVoid, returns.contains(where: { !isTrailingBareReturn($0, of: body) }) {
            throw Refusal("A return in the middle of '\(name)' can't move into the caller.")
        }
    }

    private static let harmlessAnnotations: Set<String> = ["SuppressWarnings", "Deprecated", "SafeVarargs"]

    private static func annotations(of node: SyntaxNode) -> [String] {
        let modifiers = node.namedChildren.first { $0.type == "modifiers" }
        return (modifiers?.namedChildren ?? [])
            .filter { $0.type == "annotation" || $0.type == "marker_annotation" }
            .compactMap { $0.child(byFieldName: "name")?.text.split(separator: ".").last.map(String.init) }
    }

    struct CallSite {
        let invocation: SyntaxNode
        let arguments: [SyntaxNode]
        let visibleLocals: Set<String>
    }

    private static func checkCall(_ invocation: SyntaxNode, method: Method) throws -> [SyntaxNode] {
        if let receiver = invocation.child(byFieldName: "object"), receiver.type != "this",
           !(method.isStatic && receiver.text == method.className) {
            throw Refusal("A call on another object (\(receiver.text).\(method.name)) can't be inlined.")
        }
        if classBodyRange(around: invocation) != method.classBody {
            throw Refusal("'\(method.name)' is called from a nested or anonymous class, which can't be inlined into.")
        }
        let arguments = invocation.callArguments
        guard arguments.count == method.parameters.count else {
            throw Refusal("A call of '\(method.name)' doesn't match its parameters.")
        }
        return arguments
    }
}
