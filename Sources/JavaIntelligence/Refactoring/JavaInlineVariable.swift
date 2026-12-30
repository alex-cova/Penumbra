import EditorIntelligence
import Foundation

/// Replaces every read of a local with its initializer, only when each read then gets the value it got
/// before: the initializer's effects happen once at the same moment, the state it reads can't change in
/// between, names mean the same thing, and the expression keeps its declared type.
enum JavaInlineVariable {
    static func isAvailable(
        source: String, context: RefactoringContext, url: URL, index: JavaIndex
    ) async -> Bool {
        guard context.selection.additionalRanges.isEmpty,
              let target = await resolveTarget(source: source, context: context, url: url, index: index) else { return false }
        return (try? declaration(of: target, source: source, url: url)) != nil
    }

    static func plan(
        source: String, context: RefactoringContext, url: URL, index: JavaIndex
    ) async -> WorkspaceEditPlan {
        let title = "Inline Variable"
        if !context.selection.additionalRanges.isEmpty {
            return WorkspaceEditPlan(blockingError: "Inline Variable works with a single caret or selection.", title: title)
        }
        guard let target = await resolveTarget(source: source, context: context, url: url, index: index) else {
            return WorkspaceEditPlan(blockingError: "Place the caret on a local variable to inline.", title: title)
        }
        do {
            let variable = try declaration(of: target, source: source, url: url)
            try checkSafety(variable, tree: target.tree)
            var entries: [WorkspaceEditPlanEntry] = []
            for use in variable.uses {
                let replacement = try await replacement(for: use, of: variable, tree: target.tree, url: url, index: index)
                entries.append(JavaRefactoringText.planEntry(
                    url: url, byteRange: use.byteRange, oldText: target.name, newText: replacement,
                    source: source, description: "Replace reference"
                ))
            }
            let removal = JavaSourceBytes.removalRange(of: variable.declaration)
            entries.append(JavaRefactoringText.planEntry(
                url: url, byteRange: removal, oldText: target.tree.text(in: removal), newText: "",
                source: source, description: "Remove declaration"
            ))
            return WorkspaceEditPlan(entries: entries, title: title)
        } catch let refusal as Refusal {
            return WorkspaceEditPlan(blockingError: refusal.reason, title: title)
        } catch {
            return WorkspaceEditPlan(blockingError: "Could not inline this variable.", title: title)
        }
    }

    // MARK: - Model

    private struct Refusal: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    private struct Target {
        let tree: JavaSyntaxTree
        let localID: JavaSymbolID
        let name: String
    }

    private struct Variable {
        let name: String
        let declaration: SyntaxNode
        let typeText: String
        let initializer: SyntaxNode
        let uses: [SyntaxNode]
    }

    private static func resolveTarget(
        source: String, context: RefactoringContext, url: URL, index: JavaIndex
    ) async -> Target? {
        guard let tree = JavaSyntaxParser().parse(source) else { return nil }
        if let selectionRange = JavaRefactoringText.selectionByteRange(in: source, selection: context.selection),
           !selectionRange.isEmpty,
           let declarator = localDeclarator(in: tree, covering: selectionRange) {
            guard let nameNode = declarator.child(byFieldName: "name") else { return nil }
            let id: JavaSymbolID = .local(file: url.standardizedFileURL, declarationRange: nameNode.byteRange)
            return Target(tree: tree, localID: id, name: nameNode.text)
        }
        guard let offset = JavaRefactoringText.caretUTF16Offset(in: context.cursor, source: source),
              let token = JavaRefactoringText.identifierToken(atUTF16Offset: offset, in: source) else { return nil }
        let environment = JavaReferenceEnvironment(index: index, cacheRoot: url.deletingLastPathComponent())
        guard let id = await JavaSymbolIdentity.symbolID(
            at: offset, in: source, url: url, environment: environment
        ), case .local = id else { return nil }
        return Target(tree: tree, localID: id, name: token.0.text)
    }

    private static func declaration(of target: Target, source: String, url: URL) throws -> Variable {
        guard case .local(let file, let declarationRange) = target.localID,
              JavaNavigationText.sameFile(file, url) else { throw Refusal("Only locals in this file can be inlined.") }
        guard let declarator = localDeclarator(forDeclaration: declarationRange, in: target.tree) else {
            throw Refusal("Only local variables can be inlined.")
        }
        guard let declaration = declarator.parent, declaration.type == "local_variable_declaration" else {
            throw Refusal("Parameters and other bindings cannot be inlined.")
        }
        if declaration.namedChildren(ofType: "variable_declarator").count > 1 {
            throw Refusal("Inline one variable at a time when several are declared together.")
        }
        guard let initializer = declarator.child(byFieldName: "value") else {
            throw Refusal("The variable has no initializer to inline.")
        }
        let usages = JavaLocalUsages.usages(of: target.localID, in: source)
        if usages.contains(where: { $0.kind == .write }) {
            throw Refusal("The variable is assigned after it is declared.")
        }
        let uses = usages.filter { $0.kind != .declaration }.map { target.tree.node(inByteRange: $0.byteRange) }
        let type = declaration.child(byFieldName: "type")?.text ?? "var"
        let dimensions = declarator.child(byFieldName: "dimensions")?.text ?? ""
        return Variable(name: target.name, declaration: declaration, typeText: type + dimensions, initializer: initializer, uses: uses)
    }

    // MARK: - Safety

    private static func checkSafety(_ variable: Variable, tree: JavaSyntaxTree) throws {
        let localNames = Set(tree.visibleLocals(atByteOffset: variable.declaration.startByte).map(\.name))
        let referenced = referencedNames(in: variable.initializer)

        // A local the initializer reads must keep its value.
        for name in referenced.intersection(localNames) where isWritten(name, after: variable.declaration, in: tree) {
            throw Refusal("'\(name)', which '\(variable.name)' is computed from, is assigned later.")
        }
        try checkEvaluation(of: variable, locals: localNames, tree: tree)
        try checkNames(of: variable, free: referenced.subtracting(localNames), tree: tree)
    }

    /// Moving or repeating the initializer mustn't change when, or how often, anything happens.
    private static func checkEvaluation(of variable: Variable, locals: Set<String>, tree: JavaSyntaxTree) throws {
        let initializer = variable.initializer
        if JavaExpressionShape.hasSideEffects(initializer) || initializer.type == "array_initializer" {
            try checkEffectfulMove(of: variable, locals: locals)
            return
        }
        guard readsState(initializer, locals: locals) else {
            return
        }
        for use in variable.uses {
            if isRepeated(use, after: variable.declaration) {
                throw Refusal("'\(variable.name)' is read inside a loop or lambda, where the values it reads may have changed.")
            }
            if hasEffect(between: variable.declaration.endByte, and: use.startByte, in: tree.rootNode) {
                throw Refusal("Something between the declaration and a use may change what '\(variable.name)' reads.")
            }
        }
    }

    /// Effects happen once, so there must be one use, evaluated first in the next statement.
    private static func checkEffectfulMove(of variable: Variable, locals: Set<String>) throws {
        guard variable.uses.count == 1, let use = variable.uses.first else {
            throw Refusal(variable.uses.isEmpty
                ? "'\(variable.name)' is never read, but computing it has effects that would be lost."
                : "Computing '\(variable.name)' has effects, so it can't be repeated at \(variable.uses.count) places.")
        }
        var next = variable.declaration.nextNamedSibling
        while next?.isComment == true {
            next = next?.nextNamedSibling
        }
        guard let next, next.startByte <= use.startByte, use.endByte <= next.endByte,
              isEvaluatedFirst(use, in: next, locals: locals) else {
            throw Refusal("Moving '\(variable.name)' to its use would change when its effects happen.")
        }
    }

    /// Names in the initializer must still mean the same thing at every use.
    private static func checkNames(of variable: Variable, free: Set<String>, tree: JavaSyntaxTree) throws {
        for use in variable.uses {
            let atUse = Set(tree.visibleLocals(atByteOffset: use.startByte).map(\.name))
            if let hidden = free.intersection(atUse).min() {
                throw Refusal("A local '\(hidden)' near a use would hide the '\(hidden)' that '\(variable.name)' reads.")
            }
            if isInsideClassBody(use, below: variable.declaration), !free.isEmpty || containsThis(variable.initializer) {
                throw Refusal("Inside an anonymous or local class, the initializer would refer to something else.")
            }
        }
    }

    private static func referencedNames(in root: SyntaxNode) -> Set<String> {
        var names = Set<String>()
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == "identifier" {
                let parent = node.parent
                let isMember = (parent?.type == "field_access" && parent?.child(byFieldName: "field")?.byteRange == node.byteRange)
                    || (parent?.type == "method_invocation" && parent?.child(byFieldName: "name")?.byteRange == node.byteRange)
                if !isMember { names.insert(node.text) }
            }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
        return names
    }

    /// Whether the local `name` in scope at `declaration` is assigned anywhere after it.
    private static func isWritten(_ name: String, after declaration: SyntaxNode, in tree: JavaSyntaxTree) -> Bool {
        let start = declaration.startByte
        let owners = ["method_declaration", "constructor_declaration", "lambda_expression"]
        var current = declaration.parent
        while let node = current, !owners.contains(node.type) {
            current = node.parent
        }
        var written = false
        (current ?? tree.rootNode).forEachDescendant { node in
            guard node.startByte >= start, node.type == "identifier", node.text == name, JavaLocalUsages.isWrite(node) else {
                return
            }
            written = true
        }
        return written
    }

    private static func readsState(_ node: SyntaxNode, locals: Set<String>) -> Bool {
        JavaEvaluationSafety.contains(node) { JavaEvaluationSafety.isStateRead($0, locals: locals) }
    }

    /// An effect that completes after the declaration and before the use starts.
    private static func hasEffect(between start: Int, and end: Int, in root: SyntaxNode) -> Bool {
        var found = false
        root.forEachDescendant { node in
            if node.startByte >= start, node.endByte <= end, JavaEvaluationSafety.isEffect(node) { found = true }
        }
        return found
    }

    /// Whether `use` sits in a loop, lambda or class body that begins after the declaration.
    private static func isRepeated(_ use: SyntaxNode, after declaration: SyntaxNode) -> Bool {
        var current = use.parent
        while let node = current, node.startByte >= declaration.endByte {
            if ["while_statement", "do_statement", "for_statement", "enhanced_for_statement", "lambda_expression", "class_body"].contains(node.type) {
                return true
            }
            current = node.parent
        }
        return false
    }

    /// Whether `statement` evaluates `use` exactly once, unconditionally, before anything in it that has an
    /// effect or reads state.
    private static func isEvaluatedFirst(_ use: SyntaxNode, in statement: SyntaxNode, locals: Set<String>) -> Bool {
        guard JavaEvaluationSafety.runsExactlyOnce(use, in: statement) else {
            return false
        }
        return !JavaEvaluationSafety.happens(before: use, in: statement) { node in
            JavaEvaluationSafety.isEffect(node) || JavaEvaluationSafety.isStateRead(node, locals: locals)
        }
    }

    private static func isInsideClassBody(_ use: SyntaxNode, below declaration: SyntaxNode) -> Bool {
        var current = use.parent
        while let node = current, node.startByte >= declaration.endByte {
            if node.type == "class_body" {
                return true
            }
            current = node.parent
        }
        return false
    }

    private static func containsThis(_ node: SyntaxNode) -> Bool {
        if node.type == "this" || node.type == "super" {
            return true
        }
        var found = false
        node.forEachDescendant { if $0.type == "this" || $0.type == "super" { found = true } }
        return found
    }
}

extension JavaInlineVariable {
    // MARK: - Replacement text

    /// The initializer as written at `use`, keeping the variable's declared type where the use depends on it.
    private static func replacement(
        for use: SyntaxNode, of variable: Variable, tree: JavaSyntaxTree, url: URL, index: JavaIndex
    ) async throws -> String {
        let initializer = variable.initializer
        let declared = variable.typeText
        var text = initializer.text
        if initializer.type == "array_initializer" {
            return "new \(declared)\(text)"
        }
        var exact = declared == "var"
        if !exact { exact = await isExactType(initializer, declared: declared, tree: tree, url: url, index: index) }
        if exact || keepsType(at: use, declared: declared) {
            return isPrimary(initializer) ? text : "(\(text))"
        }
        let isGeneric = declared.contains("<")
        if initializer.type == "object_creation_expression", let type = initializer.child(byFieldName: "type"),
           type.type == "generic_type", type.text.hasSuffix("<>"), let arguments = declared.firstIndex(of: "<") {
            let filled = String(type.text.dropLast(2)) + String(declared[arguments...])
            text = text.replacingOccurrences(of: type.text, with: filled)
        } else if isGeneric, !["lambda_expression", "method_reference", "identifier", "field_access"].contains(initializer.type) {
            throw Refusal("The type \(declared) of '\(variable.name)' can't be kept at a use of it.")
        }
        return "((\(declared)) \(isPrimary(initializer) ? text : "(\(text))"))"
    }

    private static func isExactType(
        _ initializer: SyntaxNode, declared: String, tree: JavaSyntaxTree, url: URL, index: JavaIndex
    ) async -> Bool {
        let stubs = JavaSourceStubBuilder.build(tree: tree, url: url)
        let context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: stubs, atByteOffset: initializer.startByte)
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            tree.visibleLocals(atByteOffset: initializer.startByte), context: context, index: index
        )
        guard let typed = await JavaExpressionTyper.typeOfExpression(initializer.text, locals: locals, context: context, index: index)
        else { return false }
        return compact(JavaCompletionItemFactory.display(typed.type)) == compact(declared)
    }

    private static func compact(_ type: String) -> String {
        type.filter { !$0.isWhitespace }.replacingOccurrences(of: "java.lang.", with: "").replacingOccurrences(of: "java.util.", with: "")
    }

    /// Whether the use's place converts to exactly the declared type, as the declaration did.
    private static func keepsType(at use: SyntaxNode, declared: String) -> Bool {
        guard let parent = use.parent else {
            return false
        }
        if parent.type == "variable_declarator", parent.child(byFieldName: "value")?.byteRange == use.byteRange,
           let type = parent.parent?.child(byFieldName: "type") {
            return compact(type.text) == compact(declared)
        }
        if parent.type == "return_statement", use.ancestor(ofType: "lambda_expression") == nil,
           let method = use.ancestor(ofType: "method_declaration"), let type = method.child(byFieldName: "type") {
            return compact(type.text) == compact(declared)
        }
        return false
    }

    private static func isPrimary(_ node: SyntaxNode) -> Bool {
        if node.type.hasSuffix("_literal") {
            return true
        }
        return ["identifier", "this", "true", "false", "field_access", "method_invocation", "array_access",
                "parenthesized_expression", "object_creation_expression"].contains(node.type)
    }

    // MARK: - Declarators

    private static func localDeclarator(in tree: JavaSyntaxTree, covering range: Range<Int>) -> SyntaxNode? {
        let node = tree.node(inByteRange: range)
        var current: SyntaxNode? = node
        while let next = current {
            if next.type == "variable_declarator" { return next }
            if next.type == "local_variable_declaration" {
                return next.namedChildren(ofType: "variable_declarator").first
            }
            current = next.parent
        }
        return nil
    }

    private static func localDeclarator(forDeclaration range: Range<Int>, in tree: JavaSyntaxTree) -> SyntaxNode? {
        let node = tree.node(atByteOffset: range.lowerBound)
        var current: SyntaxNode? = node
        while let next = current {
            if next.type == "variable_declarator",
               next.child(byFieldName: "name")?.byteRange == range {
                return next
            }
            current = next.parent
        }
        return nil
    }
}
