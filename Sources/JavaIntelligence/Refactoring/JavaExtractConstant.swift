import EditorIntelligence
import Foundation

/// Extracts a value into a `static final` field. Only literals, constants and immutable values qualify: anything
/// else would be computed once instead of each time.
enum JavaExtractConstant {
    static func suggestedName(
        source: String, selection: Selection, url: URL
    ) async -> String? {
        JavaExtractExpression.suggestedConstantName(source: source, selection: selection, url: url)
    }

    static func plan(source: String, selection: Selection, url: URL, name: String, index: JavaIndex) async -> WorkspaceEditPlan {
        let title = "Extract Constant"
        do {
            let request = JavaExtractFieldSite.Request(source: source, url: url, name: name, index: index)
            return try await plan(try await JavaExtractFieldSite.find(request, selection: selection, title: title))
        } catch let refusal as JavaExtractFieldSite.Refusal {
            return WorkspaceEditPlan(blockingError: refusal.reason, title: title)
        } catch {
            return WorkspaceEditPlan(blockingError: error.localizedDescription, title: title)
        }
    }

    private static func plan(_ site: JavaExtractFieldSite) async throws -> WorkspaceEditPlan {
        if site.kind == .annotationKind {
            throw JavaExtractFieldSite.Refusal("Extract Constant is not supported in annotation types.")
        }
        guard ["method_declaration", "constructor_declaration", "static_initializer"].contains(site.member.type) else {
            throw JavaExtractFieldSite.Refusal("Could not find a place to insert the constant.")
        }
        guard await site.constantCheck.isConstant(site.expression) else {
            throw JavaExtractFieldSite.Refusal("Only literals, constants and immutable values can become a constant: "
                + "anything else would be evaluated once instead of each time.")
        }
        let type = try await site.declaredType(isStatic: true, subject: "a constant")
        let entries = type.imports + [declaration(of: type.text, at: site), site.replacementEntry()]
        return WorkspaceEditPlan(entries: entries, warnings: site.typed.warnings, title: "Extract Constant")
    }

    /// Ahead of the member, or after the last field the value reads: a static initializer can't read a field
    /// declared later.
    private static func declaration(of type: String, at site: JavaExtractFieldSite) -> WorkspaceEditPlanEntry {
        let modifiers = site.kind == .interfaceKind ? "" : "private static final "
        let declaration = "\(modifiers)\(type) \(site.request.name) = \(site.typed.expressionText);"
        guard let after = JavaExtractExpression.endOfFields(readBy: site.expression, in: site.typeDecl),
              after > site.member.startByte else {
            return site.declarationEntry(declaration, description: "Insert constant")
        }
        let indent = JavaExtractExpression.leadingIndent(forNode: site.member, in: site.request.source)
        return site.entry(after..<after, old: "", new: "\n\(indent)\(declaration)", description: "Insert constant")
    }
}
