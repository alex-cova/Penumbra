import EditorIntelligence
import Foundation

/// Extracts an expression into a local declared before its statement, only when that doesn't change how
/// often or in what order the program evaluates things.
enum JavaExtractVariable {
    static func suggestedName(
        source: String, selection: Selection, url: URL
    ) async -> String? {
        JavaExtractExpression.suggestedName(source: source, selection: selection, url: url)
    }

    static func plan(
        source: String,
        selection: Selection,
        url: URL,
        name: String,
        index: JavaIndex
    ) async -> WorkspaceEditPlan {
        let title = "Extract Variable"
        if let problem = JavaRefactoringText.validateIdentifier(name) {
            return WorkspaceEditPlan(blockingError: problem, title: title)
        }
        let (typed, blocked) = await JavaExtractExpression.typedExpression(
            source: source, selection: selection, url: url, index: index, title: title
        )
        if let blocked { return blocked }
        guard let typed else {
            return WorkspaceEditPlan(blockingError: "Select a complete expression to extract.", title: title)
        }
        let locals = typed.context.tree.visibleLocals(atByteOffset: typed.context.expression.startByte
        )
        let resolvedLocals = await JavaExpressionTyper.resolvingVarLocals(
            locals, context: typed.context.resolutionContext, index: index
        )
        if resolvedLocals.contains(where: { $0.name == name }) {
            return WorkspaceEditPlan(blockingError: "A local named \(name) already exists here.", title: title)
        }
        guard let statement = JavaExtractExpression.enclosingStatement(for: typed.context.expression) else {
            return WorkspaceEditPlan(blockingError: "Could not find a place to insert the variable.", title: title)
        }
        if let reason = problem(
            moving: typed.context.expression, before: statement, locals: Set(locals.map(\.name)), name: name
        ) {
            return WorkspaceEditPlan(blockingError: reason, title: title)
        }

        let type = await JavaExtractExpression.declaredType(of: typed, url: url, source: source, index: index)
        var entries = type.imports
        let declaration = "final \(type.text) \(name) = \(typed.expressionText);"
        // A statement that is only the expression becomes the declaration.
        if typed.context.expression.parent?.byteRange == statement.byteRange, statement.type == "expression_statement" {
            entries.append(JavaRefactoringText.planEntry(
                url: url, byteRange: statement.byteRange, oldText: statement.text, newText: declaration,
                source: source, description: "Declare variable"
            ))
            return WorkspaceEditPlan(entries: entries, warnings: typed.warnings, title: title)
        }
        let indent = JavaExtractExpression.leadingIndent(forNode: statement, in: source)
        // The statement node starts after the line's existing indent. Inserting there would
        // repeat that indent and leave the original statement at column zero.
        let lineStart = max(0, statement.startByte - indent.utf8.count)
        entries.append(JavaRefactoringText.planEntry(
            url: url, byteRange: lineStart..<lineStart, oldText: "", newText: "\(indent)\(declaration)\n",
            source: source, description: "Insert declaration"
        ))
        entries.append(JavaRefactoringText.planEntry(
            url: url, byteRange: typed.context.expression.byteRange, oldText: typed.expressionText, newText: name,
            source: source, description: "Replace expression"
        ))
        return WorkspaceEditPlan(entries: entries, warnings: typed.warnings, title: title)
    }

    /// Why declaring `expression` before `statement` under `name` would change the program, or nil.
    static func problem(moving expression: SyntaxNode, before statement: SyntaxNode, locals: Set<String>, name: String) -> String? {
        guard let parent = statement.parent,
              ["block", "constructor_body", "switch_block_statement_group"].contains(parent.type) else {
            return "Add braces around this statement first: there is no place before it for a declaration."
        }
        guard JavaEvaluationSafety.runsExactlyOnce(expression, in: statement) else {
            return "This expression is evaluated repeatedly or only conditionally; a variable before the statement would not be."
        }
        let readsField = { (node: SyntaxNode) in JavaEvaluationSafety.isStateRead(node, locals: locals) }
        let effectful = JavaEvaluationSafety.contains(expression, where: JavaEvaluationSafety.isEffect)
        let readsState = JavaEvaluationSafety.contains(expression, where: readsField)
        if effectful || readsState, JavaEvaluationSafety.happens(before: expression, in: statement, where: JavaEvaluationSafety.isEffect) {
            return "Something earlier in the statement runs before this expression, so moving it would change the order."
        }
        if effectful, JavaEvaluationSafety.happens(before: expression, in: statement, where: readsField) {
            return "The statement reads values before this expression runs, which the expression may change."
        }
        if hidesField(named: name, from: statement) {
            return "'\(name)' is already used after this point; a local with that name would hide it."
        }
        return nil
    }

    /// A local declared before `statement` takes over every later bare use of `name` in its block, and clashes
    /// with a later declaration of it.
    private static func hidesField(named name: String, from statement: SyntaxNode) -> Bool {
        var sibling: SyntaxNode? = statement
        while let node = sibling {
            if JavaEvaluationSafety.contains(node, where: { JavaEvaluationSafety.isBareUse($0, of: name) }) {
                return true
            }
            sibling = node.nextNamedSibling
        }
        return false
    }
}
