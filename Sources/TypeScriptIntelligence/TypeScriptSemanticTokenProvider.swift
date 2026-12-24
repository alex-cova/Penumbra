import EditorIntelligence
import Foundation

/// Identifier colours from the syntactic walk. Unresolved names and predefined types are left to the grammar.
public struct TypeScriptSemanticTokenProvider: SemanticTokenProviding {
    public init() {}

    public func semanticHighlights(forSource source: String) async -> [SemanticHighlight]? {
        if Task.isCancelled { return nil }
        guard let parsed = TypeScriptAnalysis.parseShared(source) else { return nil }
        var tokens: [SemanticHighlight] = []
        var seen = Set<Int>()
        func add(bytes: Range<Int>, name: String?) {
            guard let name, !bytes.isEmpty, seen.insert(bytes.lowerBound).inserted else { return }
            let range = parsed.text.utf16Range(bytes: bytes)
            guard !range.isEmpty else { return }
            tokens.append(SemanticHighlight(range: range, highlightName: name))
        }
        let globals = Self.globalVariableStarts(parsed)
        func walk(_ declaration: TypeScriptFileModel.Declaration) {
            if Task.isCancelled { return }
            add(bytes: declaration.nameBytes, name: highlight(declaration, in: parsed, globals: globals))
            declaration.members.forEach(walk)
        }
        parsed.model.declarations.forEach(walk)
        for binding in parsed.model.bindings where !binding.isImport {
            switch binding.symbolKind {
            case .parameter, .local:
                add(bytes: binding.nameBytes, name: Self.name(for: binding, globals: globals))
            default:
                break
            }
        }
        if Task.isCancelled { return nil }
        for use in parsed.model.uses {
            if use.isCall {
                add(bytes: use.bytes, name: "function.call")
                continue
            }
            if use.isMemberProperty { continue }
            guard let start = use.bindingStart, let binding = parsed.model.binding(start: start, name: use.name) else { continue }
            switch binding.symbolKind {
            case .function, .method:
                break
            case .class, .interface, .enum, .typeAlias, .namespace, .parameter, .local, .field, .enumMember:
                add(bytes: use.bytes, name: Self.name(for: binding, globals: globals))
            }
        }
        tokens.sort { $0.range.lowerBound < $1.range.lowerBound }
        return tokens
    }

    private func highlight(
        _ declaration: TypeScriptFileModel.Declaration, in parsed: TypeScriptParsed, globals: Set<Int>
    ) -> String? {
        switch declaration.kind {
        case .class, .typeAlias, .namespace: return "type.class"
        case .interface: return "type.interface"
        case .enum: return "type.enum"
        case .function, .method: return "function.declaration"
        // `static` members keep plain `property`; everything else on a class or interface is per instance.
        case .field: return Self.isStatic(declaration, in: parsed) ? "property" : "property.instance"
        case .variable: return globals.contains(declaration.nameBytes.lowerBound) ? "variable.global" : "variable.local"
        case .enumMember: return "constant.enum"
        }
    }

    private static func name(for binding: TypeScriptFileModel.Binding, globals: Set<Int>) -> String? {
        if binding.symbolKind == .local, globals.contains(binding.nameBytes.lowerBound) { return "variable.global" }
        return binding.symbolKind.highlightName
    }

    /// Module-level variables whose value is not a function or class. Those stay with the grammar,
    /// which already colours `const f = () => {}` as a function.
    static func globalVariableStarts(_ parsed: TypeScriptParsed) -> Set<Int> {
        let callable: Set<String> = [
            "arrow_function", "function", "function_expression", "generator_function", "class", "class_expression"
        ]
        var starts = Set<Int>()
        for declaration in parsed.model.declarations where declaration.kind == .variable && declaration.isTopLevel {
            let declarator = parsed.tree.node(inByteRange: declaration.bodyBytes)
            if let value = declarator.child(byFieldName: "value"), callable.contains(value.type) { continue }
            starts.insert(declaration.nameBytes.lowerBound)
        }
        return starts
    }

    private static func isStatic(_ declaration: TypeScriptFileModel.Declaration, in parsed: TypeScriptParsed) -> Bool {
        parsed.tree.node(inByteRange: declaration.bodyBytes).children.contains { $0.type == "static" }
    }
}
