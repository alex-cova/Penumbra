import Foundation
import SwiftSyntax

/// Replace every call of a function with its body and delete it.
///
/// Two shapes are inlined: a function that is one expression, and one that returns nothing and is
/// only ever called as a statement. Anything where substituting could change what runs, or how
/// often, is refused.
public enum SwiftInlineFunction {
    public struct Outcome: Sendable {
        public var name: String
        public var nameBytes: Range<Int>
        public var callSites: [Range<Int>]
        public var edits: [SwiftTextEdit]
    }

    public static func inline(in text: String, caret: Int) -> Result<Outcome, SwiftRefactoringFailure> {
        guard let file = SwiftRefactoringFile.load(text) else {
            return .failure(.init("The file has syntax errors; fix them before refactoring."))
        }
        let functions = Collector<FunctionDeclSyntax>.all(in: file.tree)
        let calls = Collector<FunctionCallExprSyntax>.all(in: file.tree)
        func contains(_ node: some SyntaxProtocol) -> Bool {
            let range = SwiftRefactoringFile.trimmed(node)
            return range.lowerBound <= caret && caret <= range.upperBound
        }
        var wanted = functions.first { contains($0.name) }
        if wanted == nil, let call = calls.last(where: { calleeName($0).map { contains($0) } ?? false }),
           let name = calleeName(call)?.text {
            let candidates = functions.filter { $0.name.text == name && arguments(of: call, for: $0) != nil }
            if candidates.count == 1 { wanted = candidates[0] }
        }
        guard let function = wanted, let body = function.body else {
            return .failure(.init("Place the caret on a function declared in this file, or on a call to it."))
        }
        let name = function.name.text
        let words = function.modifiers.map(\.name.text)
        if words.contains("override") || words.contains("dynamic") || !function.attributes.isEmpty {
            return .failure(.init("An overriding or attributed function cannot be inlined."))
        }
        if function.genericParameterClause != nil { return .failure(.init("A generic function cannot be inlined.")) }
        if functions.filter({ $0.name.text == name }).count > 1 {
            return .failure(.init("`\(name)` is overloaded or implemented more than once here."))
        }
        let parameters = Array(function.signature.parameterClause.parameters)
        if parameters.contains(where: { $0.ellipsis != nil || $0.type.trimmedDescription.hasPrefix("inout ") }) {
            return .failure(.init("`inout` and variadic parameters cannot be substituted."))
        }

        let statements = Array(body.statements)
        let returnsValue = function.signature.returnClause.map { !["Void", "()"].contains($0.type.trimmedDescription) } ?? false
        var expression: ExprSyntax?
        if statements.count == 1 {
            if let returned = statements[0].item.as(ReturnStmtSyntax.self) { expression = returned.expression }
            else { expression = statements[0].item.as(ExprSyntax.self) }
        }
        if expression == nil {
            if returnsValue { return .failure(.init("Only a function that is a single expression can be inlined when it returns a value.")) }
            if !Collector<ReturnStmtSyntax>.all(in: body).isEmpty || !Collector<VariableDeclSyntax>.all(in: body).isEmpty {
                return .failure(.init("The body returns early or declares locals."))
            }
        }
        if body.tokens(viewMode: .sourceAccurate).contains(where: { $0.tokenKind == .identifier(name) }) {
            return .failure(.init("A recursive function cannot be inlined."))
        }

        let ownRange = SwiftRefactoringFile.trimmed(function)
        let sites = calls.filter { calleeName($0)?.text == name && !ownRange.overlaps(SwiftRefactoringFile.trimmed($0)) }
        let siteNames = Set(sites.compactMap { calleeName($0).map { SwiftRefactoringFile.trimmed($0).lowerBound } })
        let declarationName = SwiftRefactoringFile.trimmed(function.name)
        for token in file.tree.tokens(viewMode: .sourceAccurate) where token.tokenKind == .identifier(name) {
            let start = SwiftRefactoringFile.trimmed(token).lowerBound
            if start != declarationName.lowerBound, !siteNames.contains(start) {
                return .failure(.init("`\(name)` is used as a value, or names something else too."))
            }
        }
        guard !sites.isEmpty else { return .failure(.init("`\(name)` is not called in this file.")) }

        let memberNames = typeMembers(around: function)
        let usesSelf = body.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.self) }
            || file.references.contains {
                SwiftRefactoringFile.trimmed(body).overlaps($0.bytes) && $0.resolution == .outer && memberNames.contains($0.name)
            }

        var edits: [SwiftTextEdit] = []
        for site in sites {
            if let access = site.calledExpression.as(MemberAccessExprSyntax.self), access.base?.trimmedDescription != "self", usesSelf {
                return .failure(.init("The body uses the instance it is called on, which a call through another value cannot keep."))
            }
            if usesSelf, typePath(of: Syntax(site)) != typePath(of: Syntax(function)) {
                return .failure(.init("The body uses members that a caller outside the type cannot see."))
            }
            guard let bound = arguments(of: site, for: function) else {
                return .failure(.init("A call does not match the parameters."))
            }
            var values: [(declared: Int, text: String)] = []
            for (parameter, argument) in zip(parameters, bound) {
                let token = parameter.secondName ?? parameter.firstName
                let declared = SwiftRefactoringFile.trimmed(token).lowerBound
                let uses = file.references.filter {
                    if case .local(let range, _) = $0.resolution { return range.lowerBound == declared }
                    return false
                }.count
                let pure = SwiftExpressionPurity.isPure(argument)
                if !pure, expression == nil || uses != 1 {
                    return .failure(.init("`\(argument.trimmedDescription)` does something, so it cannot be repeated or dropped."))
                }
                let needsParentheses = argument.is(InfixOperatorExprSyntax.self) || argument.is(TernaryExprSyntax.self)
                    || argument.is(SequenceExprSyntax.self) || argument.is(PrefixOperatorExprSyntax.self)
                let text = file.string(SwiftRefactoringFile.trimmed(argument))
                values.append((declared, needsParentheses ? "(\(text))" : text))
            }
            func substituted(_ node: some SyntaxProtocol) -> String {
                let range = SwiftRefactoringFile.trimmed(node)
                var bytes = Array(file.utf8[range])
                let replacements = file.references.compactMap { reference -> (Range<Int>, String)? in
                    guard case .local(let declaredRange, _) = reference.resolution, range.lowerBound <= reference.bytes.lowerBound,
                          reference.bytes.upperBound <= range.upperBound,
                          let value = values.first(where: { $0.declared == declaredRange.lowerBound }) else { return nil }
                    return (reference.bytes, value.text)
                }.sorted { $0.0.lowerBound > $1.0.lowerBound }
                for (at, text) in replacements {
                    bytes.replaceSubrange(at.lowerBound - range.lowerBound..<at.upperBound - range.lowerBound, with: Array(text.utf8))
                }
                return String(decoding: bytes, as: UTF8.self)
            }

            let siteRange = SwiftRefactoringFile.trimmed(site)
            if let expression {
                var text = substituted(expression)
                var parent = site.parent
                // `try f()` around a body that is itself `try g()` needs one `try`.
                for keyword in ["try ", "await "] where text.hasPrefix(keyword) {
                    var outer = parent
                    while let current = outer, current.is(TryExprSyntax.self) || current.is(AwaitExprSyntax.self) {
                        if current.trimmedDescription.hasPrefix(keyword) { text.removeFirst(keyword.count) }
                        outer = current.parent
                    }
                }
                while let current = parent, current.is(TryExprSyntax.self) || current.is(AwaitExprSyntax.self) { parent = current.parent }
                let standsAlone = parent.map {
                    $0.is(CodeBlockItemSyntax.self) || $0.is(InitializerClauseSyntax.self) || $0.is(ReturnStmtSyntax.self)
                        || $0.is(LabeledExprSyntax.self)
                } ?? true
                let compound = expression.is(InfixOperatorExprSyntax.self) || expression.is(TernaryExprSyntax.self)
                    || expression.is(SequenceExprSyntax.self)
                edits.append(SwiftTextEdit(bytes: siteRange, replacement: compound && !standsAlone ? "(\(text))" : text))
            } else {
                guard site.parent?.is(CodeBlockItemSyntax.self) == true, let indent = file.indentation(before: siteRange.lowerBound) else {
                    return .failure(.init("A call is part of a larger statement."))
                }
                let bodyIndent = statements.first.flatMap { file.indentation(before: SwiftRefactoringFile.trimmed($0).lowerBound) } ?? ""
                let lines = statements.map { substituted($0) }.joined(separator: "\n" + bodyIndent)
                    .components(separatedBy: "\n").enumerated().map { offset, line in
                        offset == 0 ? line : line.hasPrefix(bodyIndent) ? indent + line.dropFirst(bodyIndent.count) : line
                    }
                edits.append(SwiftTextEdit(bytes: siteRange, replacement: lines.joined(separator: "\n")))
            }
        }
        // The declaration, with its doc comment and the line break that led to it.
        var start = function.position.utf8Offset
        var end = ownRange.upperBound
        if start == 0 {
            while end < file.utf8.count, file.utf8[end] == 0x0A { end += 1 }
        } else if let member = function.parent?.as(MemberBlockItemSyntax.self) {
            start = member.position.utf8Offset
        }
        edits.append(SwiftTextEdit(bytes: start..<end, replacement: ""))
        return .success(Outcome(
            name: name, nameBytes: declarationName,
            callSites: sites.compactMap { calleeName($0).map { SwiftRefactoringFile.trimmed($0) } }, edits: edits))
    }

    private static func calleeName(_ call: FunctionCallExprSyntax) -> TokenSyntax? {
        if let reference = call.calledExpression.as(DeclReferenceExprSyntax.self) { return reference.baseName }
        if let access = call.calledExpression.as(MemberAccessExprSyntax.self) { return access.declName.baseName }
        return nil
    }

    /// The expression each parameter gets in `call`, or nil when the labels do not fit.
    private static func arguments(of call: FunctionCallExprSyntax, for function: FunctionDeclSyntax) -> [ExprSyntax]? {
        guard call.trailingClosure == nil else { return nil }
        var given = Array(call.arguments)
        var result: [ExprSyntax] = []
        for parameter in function.signature.parameterClause.parameters {
            let label = parameter.firstName.text == "_" ? nil : parameter.firstName.text
            if let next = given.first, next.label?.text == label {
                result.append(next.expression)
                given.removeFirst()
            } else if let value = parameter.defaultValue?.value {
                result.append(value)
            } else {
                return nil
            }
        }
        return given.isEmpty ? result : nil
    }

    private static func typePath(of node: Syntax) -> [String] {
        var names: [String] = []
        var current = node.parent
        while let found = current {
            if let type = found.as(ExtensionDeclSyntax.self) { names.insert(type.extendedType.trimmedDescription, at: 0) }
            else if found.is(ClassDeclSyntax.self) || found.is(StructDeclSyntax.self) || found.is(EnumDeclSyntax.self)
                        || found.is(ActorDeclSyntax.self), let named = found.asProtocol(NamedDeclSyntax.self) {
                names.insert(named.name.text, at: 0)
            }
            current = found.parent
        }
        return names
    }

    private static func typeMembers(around function: FunctionDeclSyntax) -> Set<String> {
        guard let block = function.parent?.as(MemberBlockItemSyntax.self)?.parent?.as(MemberBlockItemListSyntax.self) else { return [] }
        var names = Set<String>()
        for member in block {
            if let variable = member.decl.as(VariableDeclSyntax.self) {
                for binding in variable.bindings {
                    if let pattern = binding.pattern.as(IdentifierPatternSyntax.self) { names.insert(pattern.identifier.text) }
                }
            } else if let named = member.decl.asProtocol(NamedDeclSyntax.self) {
                names.insert(named.name.text)
            }
        }
        return names
    }
}

/// Every node of one kind under a root, in source order.
final class Collector<Node: SyntaxProtocol>: SyntaxAnyVisitor {
    private var found: [Node] = []

    static func all(in root: some SyntaxProtocol) -> [Node] {
        let collector = Collector<Node>(viewMode: .sourceAccurate)
        collector.walk(root)
        return collector.found
    }

    override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
        if let match = node.as(Node.self) { found.append(match) }
        return .visitChildren
    }
}
