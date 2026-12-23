import Foundation
import SwiftSyntax

/// Turn a stored `var` into a private `_name` with a computed `name` in front of it. Code that reads or
/// writes `name` keeps working; only assignments in the type's own initializers move to the storage,
/// which must be set directly there.
public enum SwiftEncapsulateProperty {
    public static func isAvailable(in text: String, caret: Int) -> Bool {
        if case .success = edits(in: text, caret: caret) { return true }
        return false
    }

    public static func edits(in text: String, caret: Int) -> SwiftRefactoringResult {
        guard let file = SwiftRefactoringFile.load(text) else {
            return .failure(.init("The file has syntax errors; fix them before refactoring."))
        }
        let refusal = SwiftRefactoringFailure("Place the caret on the name of a stored `var` of a class, struct or actor.")
        guard let token = file.tree.token(at: AbsolutePosition(utf8Offset: min(max(caret, 0), max(file.utf8.count - 1, 0)))),
              let pattern = token.parent?.as(IdentifierPatternSyntax.self),
              let binding = pattern.parent?.as(PatternBindingSyntax.self),
              let variable = binding.parent?.parent?.as(VariableDeclSyntax.self),
              let item = variable.parent?.as(MemberBlockItemSyntax.self),
              let owner = item.parent?.parent?.parent,
              owner.is(ClassDeclSyntax.self) || owner.is(StructDeclSyntax.self) || owner.is(ActorDeclSyntax.self) else {
            return .failure(refusal)
        }
        guard variable.bindingSpecifier.tokenKind == .keyword(.var), variable.bindings.count == 1 else {
            return .failure(.init("Only a single `var` can be encapsulated."))
        }
        guard variable.attributes.isEmpty else {
            return .failure(.init("A property with a wrapper or attribute cannot be encapsulated."))
        }
        let words = variable.modifiers.map(\.name.text)
        if words.contains("lazy") || words.contains("static") || words.contains("class") || words.contains("override") {
            return .failure(.init("A lazy, static or overriding property cannot be encapsulated."))
        }
        var observersOnly = true
        if let block = binding.accessorBlock {
            switch block.accessors {
            case .getter: observersOnly = false
            case .accessors(let list):
                observersOnly = list.allSatisfy { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }
            }
        }
        guard observersOnly else { return .failure(.init("The property is computed already.")) }
        let name = pattern.identifier.text
        if let reason = typeProblem(owner: owner, file: file) { return .failure(.init(reason)) }
        // Observers move to the storage, so a use of the name in one would go through the new setter.
        if let observers = binding.accessorBlock,
           observers.tokens(viewMode: .sourceAccurate).contains(where: { $0.tokenKind == .identifier(name) }) {
            return .failure(.init("An observer of the property uses it, which would call itself after the change."))
        }
        let storage = "_" + name
        guard !name.hasPrefix("_"), !SwiftRefactoringNaming.usedNames(in: file).contains(storage) else {
            return .failure(.init("`\(storage)` is taken."))
        }
        let value = binding.initializer?.value
        let written = binding.typeAnnotation.map { file.string(SwiftRefactoringFile.trimmed($0.type)) }
        guard let type = written ?? value.flatMap(literalType) else {
            return .failure(.init("Write the property's type first."))
        }

        let range = SwiftRefactoringFile.trimmed(variable)
        let indent = file.indentation(before: range.lowerBound) ?? ""
        let unit = indent.contains("\t") ? "\t" : "    "
        // `private(set)` belongs to the property callers see; the storage is private outright.
        let access = variable.modifiers.map { file.string(SwiftRefactoringFile.trimmed($0)) }
        let kept = access.filter { !["weak", "unowned"].contains($0) }
        let head = (kept + ["var \(name): \(type)"]).joined(separator: " ")
        let storageWords = words.filter { $0 == "weak" || $0 == "unowned" }
        let nameBytes = SwiftRefactoringFile.trimmed(pattern)
        let storageHead = (["private"] + storageWords + ["var"]).joined(separator: " ")
        let storageTail = file.string(nameBytes.upperBound..<range.upperBound)
        let computed = """
            \(head) {
            \(indent)\(unit)get { \(storage) }
            \(indent)\(unit)set { \(storage) = newValue }
            \(indent)}
            """
        var edits = [SwiftTextEdit(bytes: range, replacement: "\(storageHead) \(storage)\(storageTail)\n\(indent)\(computed)")]
        edits += initializerEdits(owner: owner, name: name, file: file)
        return .success(edits)
    }

    /// What renaming a stored property would break besides the references: the initializer Swift writes
    /// for a struct, and the names it saves data under.
    private static func typeProblem(owner: Syntax, file: SwiftRefactoringFile) -> String? {
        guard let group = owner.asProtocol(DeclGroupSyntax.self), let named = owner.asProtocol(NamedDeclSyntax.self) else { return nil }
        let name = named.name.text
        if owner.is(StructDeclSyntax.self), !group.memberBlock.members.contains(where: { $0.decl.is(InitializerDeclSyntax.self) }) {
            return "`\(name)` relies on its memberwise initializer, which the change would break. Write the initializer first."
        }
        if group.attributes.contains(where: { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "Model" }) {
            return "Renaming a stored property of a `@Model` changes the saved schema."
        }
        let extensions = file.tree.statements.compactMap { $0.item.as(ExtensionDeclSyntax.self) }
            .filter { $0.extendedType.trimmedDescription == name }
        let clauses = [group.inheritanceClause] + extensions.map(\.inheritanceClause)
        let conforms = clauses.compactMap { $0 }.flatMap(\.inheritedTypes)
            .contains { ["Codable", "Encodable", "Decodable"].contains($0.type.trimmedDescription) }
        return conforms ? "`\(name)` is Codable: the saved key would become `_` plus the property's name." : nil
    }

    /// Whether the type adopts something that could be `Codable` by another name, or in another file.
    public static func mayBeCodable(in text: String, caret: Int) -> Bool {
        guard let file = SwiftRefactoringFile.load(text),
              let token = file.tree.token(at: AbsolutePosition(utf8Offset: min(max(caret, 0), max(file.utf8.count - 1, 0)))) else { return false }
        var node: Syntax? = Syntax(token)
        while let current = node {
            if let group = current.asProtocol(DeclGroupSyntax.self) { return group.inheritanceClause != nil }
            node = current.parent
        }
        return false
    }

    private static func literalType(_ value: ExprSyntax) -> String? {
        if value.is(IntegerLiteralExprSyntax.self) { return "Int" }
        if value.is(FloatLiteralExprSyntax.self) { return "Double" }
        if value.is(BooleanLiteralExprSyntax.self) { return "Bool" }
        if value.is(StringLiteralExprSyntax.self) { return "String" }
        return nil
    }

    /// `self.name = …`, and `name = …` where no parameter or local of that name is meant.
    private static func initializerEdits(owner: Syntax, name: String, file: SwiftRefactoringFile) -> [SwiftTextEdit] {
        guard let members = owner.asProtocol(DeclGroupSyntax.self)?.memberBlock.members else { return [] }
        var edits: [SwiftTextEdit] = []
        for member in members {
            guard let initializer = member.decl.as(InitializerDeclSyntax.self), let body = initializer.body else { continue }
            for token in body.tokens(viewMode: .sourceAccurate) where token.tokenKind == .identifier(name) {
                guard let reference = token.parent?.as(DeclReferenceExprSyntax.self) else { continue }
                var target: Syntax = Syntax(reference)
                if let access = reference.parent?.as(MemberAccessExprSyntax.self), access.declName.id == reference.id {
                    guard access.base?.trimmedDescription == "self" else { continue }
                    target = Syntax(access)
                } else {
                    let bytes = SwiftRefactoringFile.trimmed(reference)
                    let isMember = file.references.contains { $0.bytes == bytes && $0.resolution == .outer }
                    guard isMember else { continue }
                }
                guard isAssigned(target) else { continue }
                edits.append(SwiftTextEdit(bytes: SwiftRefactoringFile.trimmed(token), replacement: "_" + name))
            }
        }
        return edits
    }

    /// Whether `node` is the left side of an assignment, folded or not.
    private static func isAssigned(_ node: Syntax) -> Bool {
        guard let parent = node.parent else { return false }
        if let infix = parent.as(InfixOperatorExprSyntax.self) {
            return infix.leftOperand.id == node.id && infix.operator.is(AssignmentExprSyntax.self)
        }
        return false
    }
}
