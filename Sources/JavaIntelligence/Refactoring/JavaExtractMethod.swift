import EditorIntelligence
import Foundation

/// Extracts an expression or statements into a private method. The method takes the caller's locals it reads
/// and hands back the one value the caller needs afterwards; anything that can't keep the program's behavior
/// that way (returns, outward jumps, several results) is refused.
enum JavaExtractMethod {
    typealias Context = JavaExtractExpression.MethodExtractionContext
    typealias Refusal = JavaExtractMethodDataflow.Refusal

    private struct Request {
        let source: String
        let url: URL
        let name: String
        let index: JavaIndex
    }

    private struct Signature {
        let parameters: [String]
        let parameterTypes: [String]
        let returnType: String
        let warnings: [String]
    }

    static func suggestedName(source: String, selection: Selection, url: URL) async -> String? {
        JavaExtractExpression.suggestedMethodName(source: source, selection: selection)
    }

    static func plan(source: String, selection: Selection, url: URL, name: String, index: JavaIndex) async -> WorkspaceEditPlan {
        let title = "Extract Method"
        if let problem = JavaRefactoringText.validateIdentifier(name) {
            return WorkspaceEditPlan(blockingError: problem, title: title)
        }
        guard let context = JavaExtractExpression.parseMethodContext(source: source, selection: selection, url: url) else {
            return WorkspaceEditPlan(blockingError: "Select a complete expression or one or more statements to extract.", title: title)
        }
        do {
            return try await plan(Request(source: source, url: url, name: name, index: index), context: context)
        } catch let refusal as Refusal {
            return WorkspaceEditPlan(blockingError: refusal.reason, title: title)
        } catch {
            return WorkspaceEditPlan(blockingError: "Could not analyze the selection.", title: title)
        }
    }

    private static func plan(_ request: Request, context: Context) async throws -> WorkspaceEditPlan {
        try checkTarget(for: request.name, context: context)
        let dataflow = try await JavaExtractMethodDataflow.analyze(context, index: request.index)
        if await inheritedMethod(named: request.name, arity: dataflow.parameters.count, context: context, index: request.index) {
            throw Refusal("A superclass or interface already has a method \(request.name) with these arguments; "
                + "a new one would override it.")
        }
        var writer = JavaTypeWriter(source: request.source, tree: context.tree, fileStubs: context.fileStubs, index: request.index)
        let signature = try await signature(for: dataflow, context: context, writer: &writer, index: request.index)
        var entries = writer.importEntries(url: request.url, source: request.source)
        entries.append(methodEntry(request, context: context, dataflow: dataflow, signature: signature))
        entries.append(callEntry(request, context: context, dataflow: dataflow, signature: signature))
        return WorkspaceEditPlan(entries: entries, warnings: signature.warnings, title: "Extract Method")
    }

    private static func checkTarget(for name: String, context: Context) throws {
        guard let anchor = context.expression ?? context.statements.first,
              let typeDecl = JavaExtractExpression.enclosingTypeDeclaration(for: anchor),
              let kind = JavaExtractExpression.typeKind(of: typeDecl) else {
            throw Refusal("Could not find an enclosing type.")
        }
        if kind == .annotationKind {
            throw Refusal("Extract Method is not supported in annotation types.")
        }
        if kind == .recordKind {
            throw Refusal("Extract Method is not supported in records yet.")
        }
        if JavaExtractExpression.methodNames(in: typeDecl).contains(name) {
            throw Refusal("A method named \(name) already exists in this type.")
        }
    }

    private static func inheritedMethod(named name: String, arity: Int, context: Context, index: JavaIndex) async -> Bool {
        let resolution = JavaCompletionProvider.resolutionContext(
            in: context.tree, fileStubs: context.fileStubs, atByteOffset: context.selectedRange.lowerBound
        )
        guard let own = resolution.enclosingTypeQualifiedNames.first else {
            return false
        }
        for type in await JavaMemberLookup.supertypeClosure(of: own, index: index) where type != own {
            guard let stub = await index.classStub(qualifiedName: type) else {
                continue
            }
            if stub.methods.contains(where: { !$0.isConstructor && $0.name == name && $0.parameters.count == arity }) {
                return true
            }
        }
        return false
    }

    // MARK: - Signature

    private static func signature(
        for dataflow: JavaExtractMethodDataflow, context: Context, writer: inout JavaTypeWriter, index: JavaIndex
    ) async throws -> Signature {
        var parameters: [String] = []
        var types: [String] = []
        for parameter in dataflow.parameters {
            let resolved = await JavaTypeResolver.resolve(parameter.type, context: context.resolutionContext, index: index)
            if case .unresolved("var", _) = resolved {
                throw Refusal("Cannot infer the type of parameter \(parameter.name).")
            }
            let type = await writer.text(for: resolved)
            types.append(type)
            parameters.append("\(type) \(parameter.name)")
        }
        let returned = try await returnedType(context: context, dataflow: dataflow, index: index)
        let returnType: String
        if let expression = context.expression, let declared = JavaExtractExpression.declaredTypeText(initializedBy: expression) {
            returnType = declared
        } else {
            returnType = await writer.text(for: returned.type)
        }
        let warnings = returned.isApproximate ? ["The return type is approximate."] : []
        return Signature(parameters: parameters, parameterTypes: types, returnType: returnType, warnings: warnings)
    }

    private static func returnedType(
        context: Context, dataflow: JavaExtractMethodDataflow, index: JavaIndex
    ) async throws -> (type: JavaTypeRef, isApproximate: Bool) {
        if let output = dataflow.output {
            let resolved = await JavaTypeResolver.resolve(output.type, context: context.resolutionContext, index: index)
            if case .unresolved("var", _) = resolved {
                throw Refusal("Cannot infer the type of \(output.name).")
            }
            return (resolved, false)
        }
        if let expression = context.expression {
            return try await typed(expression, context: context, index: index, failure: "Cannot infer the expression's type.")
        }
        if let value = returnedValue(context) {
            let result = try await typed(value, context: context, index: index, failure: "Cannot infer the return type.")
            return (result.type, false)
        }
        return (.void, false)
    }

    private static func typed(
        _ expression: SyntaxNode, context: Context, index: JavaIndex, failure: String
    ) async throws -> (type: JavaTypeRef, isApproximate: Bool) {
        let locals = context.tree.visibleLocals(atByteOffset: context.selectedRange.lowerBound)
        let resolvedLocals = await JavaExpressionTyper.resolvingVarLocals(locals, context: context.resolutionContext, index: index)
        guard let typed = await JavaExpressionTyper.typeOfExpression(
            expression.text, locals: resolvedLocals, context: context.resolutionContext, index: index
        ), !typed.isTypeReference else {
            throw Refusal(failure)
        }
        let resolved = await JavaTypeResolver.resolve(typed.type, context: context.resolutionContext, index: index)
        return (resolved, resolved != typed.type)
    }

    /// The value of a selection that is one `return` statement.
    private static func returnedValue(_ context: Context) -> SyntaxNode? {
        guard context.statements.count == 1, context.statements[0].type == "return_statement" else {
            return nil
        }
        return context.statements[0].child(byFieldName: "value") ?? context.statements[0].namedChild(at: 0)
    }

    // MARK: - Text

    private static func methodEntry(
        _ request: Request, context: Context, dataflow: JavaExtractMethodDataflow, signature: Signature
    ) -> WorkspaceEditPlanEntry {
        let memberIndent = JavaExtractExpression.leadingIndent(forNode: context.enclosingMethod, in: request.source)
        let bodyIndent = memberIndent + "    "
        let staticKeyword = context.isStaticContext ? "static " : ""
        let typeParameters = typeParameterClause(
            for: signature.parameterTypes + [signature.returnType], method: context.enclosingMethod
        )
        let thrown = JavaExtractMethodDataflow.thrownTypes(around: context)
        let throwsClause = thrown.isEmpty ? "" : " throws \(thrown.joined(separator: ", "))"
        let parameterList = signature.parameters.joined(separator: ", ")
        let header = "private \(staticKeyword)\(typeParameters)\(signature.returnType) \(request.name)(\(parameterList))\(throwsClause)"
        var text = "\(memberIndent)\(header) {\n"
        text += methodBody(for: context, bodyIndent: bodyIndent, isVoid: signature.returnType == "void")
        if let output = dataflow.output {
            text += "\(bodyIndent)return \(output.name);\n"
        }
        text += "\(memberIndent)}\n"
        let end = context.enclosingMethod.endByte
        return JavaRefactoringText.planEntry(
            url: request.url, byteRange: end..<end, oldText: "", newText: "\n" + text, source: request.source,
            description: "Insert method"
        )
    }

    private static func callEntry(
        _ request: Request, context: Context, dataflow: JavaExtractMethodDataflow, signature: Signature
    ) -> WorkspaceEditPlanEntry {
        let call = "\(request.name)(\(dataflow.parameters.map(\.name).joined(separator: ", ")))"
        let replacement: String
        if let output = dataflow.output {
            replacement = dataflow.outputDeclaredInside ? "\(signature.returnType) \(output.name) = \(call);" : "\(output.name) = \(call);"
        } else if context.expression != nil {
            replacement = call
        } else {
            replacement = returnedValue(context) != nil ? "return \(call);" : call + ";"
        }
        return JavaRefactoringText.planEntry(
            url: request.url, byteRange: context.selectedRange, oldText: context.selectedText, newText: replacement,
            source: request.source, description: "Replace selection"
        )
    }

    /// The enclosing method's type parameters, when the new signature names one of them.
    private static func typeParameterClause(for types: [String], method: SyntaxNode) -> String {
        guard let parameters = method.child(byFieldName: "type_parameters") else {
            return ""
        }
        let names = parameters.namedChildren(ofType: "type_parameter").compactMap { $0.namedChildren.first?.text }
        let words = types.flatMap { $0.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init) }
        return names.contains { words.contains($0) } ? "\(parameters.text) " : ""
    }

    private static func methodBody(for context: Context, bodyIndent: String, isVoid: Bool) -> String {
        if let expression = context.expression {
            return "\(bodyIndent)\(isVoid ? "" : "return ")\(expression.text);\n"
        }
        if let value = returnedValue(context) {
            return "\(bodyIndent)return \(value.text);\n"
        }
        return JavaExtractExpression.reindentedBody(context.selectedText, bodyIndent: bodyIndent)
    }
}
