import Foundation
import SwiftSyntax

/// Move a top-level type, with its doc comment and its extensions in this file, into `Name.swift`.
public enum SwiftMoveTypeToFile {
    public struct Outcome: Sendable {
        public var name: String
        public var edits: [SwiftTextEdit]
        public var file: String
    }

    public static func move(from text: String, caret: Int) -> Result<Outcome, SwiftRefactoringFailure> {
        guard let file = SwiftRefactoringFile.load(text) else {
            return .failure(.init("The file has syntax errors; fix them before refactoring."))
        }
        let items = Array(file.tree.statements)
        func named(_ item: CodeBlockItemSyntax) -> (name: String, token: TokenSyntax, isType: Bool)? {
            let decl = item.item
            if let type = decl.as(ClassDeclSyntax.self) { return (type.name.text, type.name, true) }
            if let type = decl.as(StructDeclSyntax.self) { return (type.name.text, type.name, true) }
            if let type = decl.as(EnumDeclSyntax.self) { return (type.name.text, type.name, true) }
            if let type = decl.as(ActorDeclSyntax.self) { return (type.name.text, type.name, true) }
            if let type = decl.as(ProtocolDeclSyntax.self) { return (type.name.text, type.name, true) }
            return nil
        }
        guard let target = items.first(where: { item in
            guard let found = named(item) else { return false }
            let range = SwiftRefactoringFile.trimmed(found.token)
            return range.lowerBound <= caret && caret <= range.upperBound
        }), let name = named(target)?.name else {
            return .failure(.init("Place the caret on the name of a top-level type."))
        }
        guard items.filter({ named($0) != nil }).count > 1 else {
            return .failure(.init("The type is the only one in this file."))
        }
        let moved = items.filter { item in
            item.id == target.id || item.item.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription == name
        }
        let movedIDs = Set(moved.map(\.id))

        // A `private` or `fileprivate` name cannot be reached from the other side of the split.
        func hidden(_ items: [CodeBlockItemSyntax]) -> Set<String> {
            final class Visitor: SyntaxVisitor {
                var names = Set<String>()
                init() { super.init(viewMode: .sourceAccurate) }
                override func visitPost(_ node: DeclModifierSyntax) {
                    guard ["private", "fileprivate"].contains(node.name.text), node.detail == nil,
                          let declaration = node.parent?.parent else { return }
                    if let named = declaration.asProtocol(NamedDeclSyntax.self) { names.insert(named.name.text) }
                    if let variable = declaration.as(VariableDeclSyntax.self) {
                        for binding in variable.bindings {
                            if let pattern = binding.pattern.as(IdentifierPatternSyntax.self) {
                                names.insert(pattern.identifier.text)
                            }
                        }
                    }
                }
            }
            let visitor = Visitor()
            items.forEach { visitor.walk($0) }
            return visitor.names
        }
        func mentioned(_ items: [CodeBlockItemSyntax]) -> Set<String> {
            var names = Set<String>()
            for item in items {
                for token in item.tokens(viewMode: .sourceAccurate) {
                    if case .identifier(let text) = token.tokenKind { names.insert(text) }
                }
            }
            return names
        }
        let staying = items.filter { !movedIDs.contains($0.id) && !$0.item.is(ImportDeclSyntax.self) }
        let broken = hidden(staying).intersection(mentioned(moved)).union(hidden(moved).intersection(mentioned(staying)))
        if let first = broken.sorted().first {
            return .failure(.init("`\(first)` is private to this file and would be out of reach after the move."))
        }

        let imports = items.compactMap { $0.item.as(ImportDeclSyntax.self)?.trimmedDescription }
        var contents = imports.isEmpty ? "" : imports.joined(separator: "\n") + "\n\n"
        var edits: [SwiftTextEdit] = []
        var pieces: [String] = []
        for item in moved {
            // With the trivia before it: the blank line and doc comment leave together, and two
            // neighbouring removals never overlap.
            let start = item.position.utf8Offset
            var end = SwiftRefactoringFile.trimmed(item).upperBound
            pieces.append(String(file.string(start..<end).drop { $0 == "\n" || $0 == "\r" }))
            // The first item of a file has nothing before it, so it takes what follows.
            if start == 0 {
                let limit = moved.first { $0.position.utf8Offset >= end }?.position.utf8Offset ?? file.utf8.count
                while end < limit, file.utf8[end] == 0x0A { end += 1 }
            }
            edits.append(SwiftTextEdit(bytes: start..<end, replacement: ""))
        }
        contents += pieces.joined(separator: "\n\n") + "\n"
        return .success(Outcome(name: name, edits: edits, file: contents))
    }
}
