import EditorIntelligence
import Foundation

/// Extracts a value into an instance field. A constant value initializes the field where it is declared; anything
/// else is assigned where it was computed, so it is evaluated as often as before.
enum JavaExtractField {
    static func suggestedName(
        source: String, selection: Selection, url: URL
    ) async -> String? {
        JavaExtractExpression.suggestedName(source: source, selection: selection, url: url)
    }

    static func plan(source: String, selection: Selection, url: URL, name: String, index: JavaIndex) async -> WorkspaceEditPlan {
        let title = "Extract Field"
        do {
            let request = JavaExtractFieldSite.Request(source: source, url: url, name: name, index: index)
            return try await plan(try await JavaExtractFieldSite.find(request, selection: selection, title: title))
        } catch let refusal as JavaExtractFieldSite.Refusal {
            return WorkspaceEditPlan(blockingError: refusal.reason, title: title)
        } catch {
            return WorkspaceEditPlan(blockingError: error.localizedDescription, title: title)
        }
    }

    /// The field alone, without a value, and its imports: for an edit that writes the assignment itself (the
    /// `.field` postfix template). Nil when the field can't be introduced.
    static func declaration(
        source: String, selection: Selection, url: URL, name: String, index: JavaIndex
    ) async -> [WorkspaceEditPlanEntry]? {
        let request = JavaExtractFieldSite.Request(source: source, url: url, name: name, index: index)
        do {
            let site = try await JavaExtractFieldSite.find(request, selection: selection, title: "Extract Field")
            try checkTarget(site)
            let type = try await site.declaredType(isStatic: false, subject: "a field")
            return type.imports + [site.declarationEntry("private \(type.text) \(name);", description: "Insert field")]
        } catch {
            return nil
        }
    }

    private static func plan(_ site: JavaExtractFieldSite) async throws -> WorkspaceEditPlan {
        try checkTarget(site)
        let type = try await site.declaredType(isStatic: false, subject: "a field")
        // A superclass constructor can call into this class before field initializers run. Only a `final` field
        // with a compile-time constant reads right that early.
        let extendsClass = site.typeDecl.child(byFieldName: "superclass") != nil
        var initializesAtDeclaration = JavaConstantExpression.isCompileTimeConstant(site.expression)
        if !initializesAtDeclaration, !extendsClass {
            initializesAtDeclaration = await site.constantCheck.isConstant(site.expression)
        }
        var entries = type.imports
        if initializesAtDeclaration {
            let modifiers = extendsClass ? "private final" : "private"
            let declaration = "\(modifiers) \(type.text) \(site.request.name) = \(site.typed.expressionText);"
            entries += [site.declarationEntry(declaration, description: "Insert field"), site.replacementEntry()]
        } else {
            entries += try assignedInPlace(site, type: type.text)
        }
        return WorkspaceEditPlan(entries: entries, warnings: site.typed.warnings, title: "Extract Field")
    }

    private static func checkTarget(_ site: JavaExtractFieldSite) throws {
        if site.kind == .interfaceKind || site.kind == .annotationKind {
            throw JavaExtractFieldSite.Refusal("Interfaces cannot have instance fields.")
        }
        if site.kind == .recordKind {
            throw JavaExtractFieldSite.Refusal("Extract Field is not supported in records yet.")
        }
        if JavaCompletionProvider.isStaticContext(tree: site.typed.context.tree, offset: site.expression.startByte) {
            throw JavaExtractFieldSite.Refusal("An instance field cannot be extracted from a static context. Try Extract Constant instead.")
        }
        guard site.member.type == "method_declaration" || site.member.type == "constructor_declaration" else {
            throw JavaExtractFieldSite.Refusal("Could not find a method to place the field near.")
        }
    }

    /// The field declared without a value, assigned just before the statement that computed it.
    private static func assignedInPlace(_ site: JavaExtractFieldSite, type: String) throws -> [WorkspaceEditPlanEntry] {
        let name = site.request.name
        guard let statement = JavaExtractExpression.enclosingStatement(for: site.expression) else {
            throw JavaExtractFieldSite.Refusal("Could not find where to assign the field.")
        }
        if let reason = JavaExtractVariable.problem(moving: site.expression, before: statement, locals: site.locals, name: name) {
            throw JavaExtractFieldSite.Refusal(reason)
        }
        if JavaEvaluationSafety.happens(before: site.expression, in: statement, where: JavaEvaluationSafety.isEffect) {
            throw JavaExtractFieldSite.Refusal("Something earlier in the statement could change the field before it is read.")
        }
        let field = site.declarationEntry("private \(type) \(name);", description: "Insert field")
        let assignment = "\(name) = \(site.typed.expressionText);"
        if site.expression.parent?.byteRange == statement.byteRange, statement.type == "expression_statement" {
            return [field, site.entry(statement.byteRange, old: statement.text, new: assignment, description: "Assign field")]
        }
        let indent = JavaExtractExpression.leadingIndent(forNode: statement, in: site.request.source)
        let lineStart = max(0, statement.startByte - indent.utf8.count)
        let insert = site.entry(lineStart..<lineStart, old: "", new: "\(indent)\(assignment)\n", description: "Assign field")
        return [field, insert, site.replacementEntry()]
    }
}
