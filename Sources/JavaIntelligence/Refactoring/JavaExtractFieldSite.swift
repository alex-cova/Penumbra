import EditorIntelligence
import Foundation

/// A selected expression about to become a field: its type, the class and member around it, and the checks Extract
/// Constant and Extract Field share.
struct JavaExtractFieldSite {
    struct Refusal: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    struct Request {
        let source: String
        let url: URL
        let name: String
        let index: JavaIndex
    }

    let request: Request
    let typed: JavaExtractExpression.TypedExpression
    let typeDecl: SyntaxNode
    let kind: JavaTypeKind
    let member: SyntaxNode

    var expression: SyntaxNode { typed.context.expression }

    var locals: Set<String> {
        Set(typed.context.tree.visibleLocals(atByteOffset: expression.startByte).map(\.name))
    }

    var constantCheck: JavaConstantExpression {
        JavaConstantExpression(
            context: typed.context.resolutionContext, fileStubs: typed.context.fileStubs, index: request.index, locals: locals
        )
    }

    /// Refuses unless the selection is a typed expression in a class that doesn't use `request.name` yet: a new
    /// field would take over those uses.
    static func find(_ request: Request, selection: Selection, title: String) async throws -> Self {
        if let problem = JavaRefactoringText.validateIdentifier(request.name) {
            throw Refusal(problem)
        }
        let (typed, blocked) = await JavaExtractExpression.typedExpression(
            source: request.source, selection: selection, url: request.url, index: request.index, title: title
        )
        guard let typed else {
            throw Refusal(blocked?.blockingError ?? "Select a complete expression to extract.")
        }
        let expression = typed.context.expression
        guard let typeDecl = JavaExtractExpression.enclosingTypeDeclaration(for: expression),
              let kind = JavaExtractExpression.typeKind(of: typeDecl) else {
            throw Refusal("Could not find an enclosing type.")
        }
        if JavaExtractExpression.fieldNames(in: typeDecl).contains(request.name) {
            throw Refusal("A field named \(request.name) already exists in this type.")
        }
        if JavaEvaluationSafety.contains(typeDecl, where: { JavaEvaluationSafety.isBareUse($0, of: request.name) }) {
            throw Refusal("'\(request.name)' is already used in this class; a field with that name would take over those uses.")
        }
        guard let member = JavaExtractExpression.enclosingMember(for: expression) else {
            throw Refusal("Could not find a member to place the field near.")
        }
        return Self(request: request, typed: typed, typeDecl: typeDecl, kind: kind, member: member)
    }

    /// The type to write, refused when it names something only visible inside the method.
    func declaredType(isStatic: Bool, subject: String) async throws -> (text: String, imports: [WorkspaceEditPlanEntry]) {
        let type = await JavaExtractExpression.declaredType(of: typed, url: request.url, source: request.source, index: request.index)
        if let hidden = JavaExtractExpression.typeNameOutOfScope(in: type.text, around: expression, isStatic: isStatic) {
            throw Refusal("The type uses \(hidden), which \(subject) can't name.")
        }
        return type
    }

    /// Inserts `declaration` as a member ahead of `member` and its comments.
    func declarationEntry(_ declaration: String, description: String) -> WorkspaceEditPlanEntry {
        let indent = JavaExtractExpression.leadingIndent(forNode: member, in: request.source)
        let offset = JavaExtractExpression.insertionOffset(before: member, in: request.source)
        return entry(offset..<offset, old: "", new: "\(indent)\(declaration)\n\n", description: description)
    }

    func replacementEntry() -> WorkspaceEditPlanEntry {
        entry(expression.byteRange, old: typed.expressionText, new: request.name, description: "Replace expression")
    }

    func entry(_ range: Range<Int>, old: String, new: String, description: String) -> WorkspaceEditPlanEntry {
        JavaRefactoringText.planEntry(
            url: request.url, byteRange: range, oldText: old, newText: new, source: request.source, description: description
        )
    }
}
