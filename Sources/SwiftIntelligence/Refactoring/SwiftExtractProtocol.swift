import Foundation
import SwiftSyntax

/// A new protocol listing a type's methods and properties, in a file of its own, with the type
/// conforming to it.
public enum SwiftExtractProtocol {
    public struct Outcome: Sendable {
        public var edits: [SwiftTextEdit]
        public var file: String
        public var skipped: [String]
    }

    public static func typeName(in text: String, caret: Int) -> String? {
        guard let file = SwiftRefactoringFile.load(text), let type = type(at: caret, file: file) else { return nil }
        return type.name.text
    }

    private static func type(at caret: Int, file: SwiftRefactoringFile) -> (any DeclGroupSyntax & NamedDeclSyntax)? {
        guard let token = file.tree.token(at: AbsolutePosition(utf8Offset: min(max(caret, 0), max(file.utf8.count - 1, 0)))),
              case .identifier = token.tokenKind, let parent = token.parent else { return nil }
        let found: (any DeclGroupSyntax & NamedDeclSyntax)? =
            parent.as(ClassDeclSyntax.self) ?? parent.as(StructDeclSyntax.self)
            ?? parent.as(EnumDeclSyntax.self) ?? parent.as(ActorDeclSyntax.self)
        return found?.name.id == token.id ? found : nil
    }

    public static func extract(from text: String, caret: Int, name: String) -> Result<Outcome, SwiftRefactoringFailure> {
        guard let file = SwiftRefactoringFile.load(text), let type = type(at: caret, file: file) else {
            return .failure(.init("Place the caret on the name of a class, struct, enum or actor."))
        }
        guard !SwiftRefactoringNaming.usedNames(in: file).contains(name) else {
            return .failure(.init("`\(name)` is taken."))
        }
        var requirements: [String] = []
        var skipped: [String] = []
        for member in type.memberBlock.members {
            if let function = member.decl.as(FunctionDeclSyntax.self) {
                guard isVisible(function.modifiers) else { continue }
                var signature = function.signature
                // A requirement cannot give a default value.
                signature.parameterClause.parameters = FunctionParameterListSyntax(signature.parameterClause.parameters.map {
                    var parameter = $0
                    if parameter.defaultValue != nil {
                        parameter.defaultValue = nil
                        parameter.type = parameter.type.with(\.trailingTrivia, [])
                    }
                    return parameter
                })
                var head = function.modifiers.map(\.name.text).filter { ["static", "mutating"].contains($0) }
                head.append("func")
                var line = head.joined(separator: " ") + " " + function.name.text
                line += function.genericParameterClause?.trimmedDescription ?? ""
                line += signature.trimmedDescription
                if let clause = function.genericWhereClause { line += " " + clause.trimmedDescription }
                requirements.append(line)
            } else if let variable = member.decl.as(VariableDeclSyntax.self) {
                guard isVisible(variable.modifiers) else { continue }
                let isStatic = variable.modifiers.contains { $0.name.text == "static" }
                for binding in variable.bindings {
                    guard let property = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
                    let written = binding.typeAnnotation?.type.trimmedDescription
                    let value = binding.initializer?.value
                    let literal: String? = value.flatMap {
                        if $0.is(IntegerLiteralExprSyntax.self) { return "Int" }
                        if $0.is(FloatLiteralExprSyntax.self) { return "Double" }
                        if $0.is(BooleanLiteralExprSyntax.self) { return "Bool" }
                        if $0.is(StringLiteralExprSyntax.self) { return "String" }
                        return nil
                    }
                    guard let type = written ?? literal else {
                        skipped.append(property)
                        continue
                    }
                    let words = variable.modifiers.map { $0.trimmedDescription }
                    var settable = variable.bindingSpecifier.text == "var"
                        && !words.contains("private(set)") && !words.contains("fileprivate(set)")
                    if let block = binding.accessorBlock {
                        switch block.accessors {
                        case .getter: settable = false
                        case .accessors(let list):
                            let names = list.map(\.accessorSpecifier.text)
                            if names.contains("get") { settable = names.contains("set") }
                        }
                    }
                    requirements.append(
                        "\(isStatic ? "static " : "")var \(property): \(type) { get \(settable ? "set " : "")}")
                }
            }
        }
        guard !requirements.isEmpty else { return .failure(.init("The type has no methods or properties to list.")) }

        let isPublic = type.modifiers.contains { ["public", "open"].contains($0.name.text) }
        let imports = file.tree.statements.compactMap { $0.item.as(ImportDeclSyntax.self)?.trimmedDescription }
        var contents = imports.isEmpty ? "" : imports.joined(separator: "\n") + "\n\n"
        contents += "\(isPublic ? "public " : "")protocol \(name) {\n"
        contents += requirements.map { "    \($0)" }.joined(separator: "\n") + "\n}\n"

        let edit: SwiftTextEdit
        if let clause = type.inheritanceClause, let last = clause.inheritedTypes.last {
            let end = SwiftRefactoringFile.trimmed(last).upperBound
            edit = SwiftTextEdit(bytes: end..<end, replacement: ", \(name)")
        } else {
            let header = type.genericParameterClauseEnd ?? SwiftRefactoringFile.trimmed(type.name).upperBound
            edit = SwiftTextEdit(bytes: header..<header, replacement: ": \(name)")
        }
        return .success(Outcome(edits: [edit], file: contents, skipped: skipped))
    }

    private static func isVisible(_ modifiers: DeclModifierListSyntax) -> Bool {
        !modifiers.contains { ["private", "fileprivate"].contains($0.name.text) && $0.detail == nil }
    }
}

private extension DeclGroupSyntax {
    /// Where the generic parameters end, when there are any.
    var genericParameterClauseEnd: Int? {
        let clause = self.as(ClassDeclSyntax.self)?.genericParameterClause
            ?? self.as(StructDeclSyntax.self)?.genericParameterClause
            ?? self.as(EnumDeclSyntax.self)?.genericParameterClause
            ?? self.as(ActorDeclSyntax.self)?.genericParameterClause
        return clause.map { SwiftRefactoringFile.trimmed($0).upperBound }
    }
}
