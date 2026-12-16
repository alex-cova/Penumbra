import EditorIntelligence
import LanguageSyntax
import TreeSitterKotlin

/// File-local Kotlin bindings. No classpath, type inference or resolution of arbitrary receivers.
public struct KotlinSemanticTokenProvider: SemanticTokenProviding {
    public init() {}

    public func semanticHighlights(forSource source: String) async -> [SemanticHighlight]? {
        guard !Task.isCancelled, let tree = SyntaxParser(language: tree_sitter_kotlin()).parse(source),
              !Task.isCancelled else { return nil }
        // The walk emits names in source order. Advance once, even on a single very long line.
        let ascii = source.utf8.count == source.utf16.count
        var byte = 0
        var units = 0
        func offset(_ end: Int) -> Int {
            if ascii { return end }
            while byte < end {
                let value = tree.sourceBytes[byte]
                if value & 0xC0 != 0x80 { units += value >= 0xF0 ? 2 : 1 }
                byte += 1
            }
            return units
        }

        var tokens: [SemanticHighlight] = []
        var scopes: [[String: String]] = [[:]]
        var classScope: Int?

        func emit(_ id: SyntaxNode, _ role: String) {
            guard !id.byteRange.isEmpty, id.startByte >= byte else { return }
            let start = offset(id.startByte)
            tokens.append(SemanticHighlight(range: start..<offset(id.endByte), highlightName: role))
        }

        func binding(_ node: SyntaxNode, base: String) -> (SyntaxNode, String)? {
            let children = node.namedChildren
            let variable = children.first { $0.type == "variable_declaration" }
            guard let id = (variable ?? node).namedChildren.first(where: { $0.type == "simple_identifier" }),
                  variable != nil || node.type == "class_parameter" else { return nil }
            let kind = children.first { $0.type == "binding_pattern_kind" }?.text
            guard kind != nil else { return nil }
            return (id, kind == "var" ? base + ".mutable" : base)
        }

        func predeclare(_ node: SyntaxNode, base: String) {
            for child in node.namedChildren where child.type == "property_declaration" || child.type == "class_parameter" {
                if Task.isCancelled { return }
                if let (id, role) = binding(child, base: base) {
                    scopes[scopes.count - 1][id.text] = role
                }
            }
        }

        func walk(_ node: SyntaxNode, depth: Int) {
            guard depth <= 160, !Task.isCancelled, !node.isError else { return }
            let kind = node.type
            let savedClass = classScope
            let scoped: Bool
            switch kind {
            case "class_declaration", "object_declaration", "function_declaration", "statements",
                 "lambda_literal", "for_statement", "catch_block", "secondary_constructor":
                scoped = true
                scopes.append([:])
            default:
                scoped = false
            }
            defer {
                if scoped { scopes.removeLast() }
                classScope = savedClass
            }

            switch kind {
            case "class_declaration", "object_declaration":
                classScope = scopes.count - 1
                for child in node.namedChildren where child.type == "primary_constructor" || child.type == "class_body" {
                    predeclare(child, base: "property.instance")
                }
            case "lambda_literal":
                if node.firstNamedChild(ofType: "lambda_parameters") == nil {
                    scopes[scopes.count - 1]["it"] = "variable.builtin"
                }
            case "class_parameter", "property_declaration":
                let base = scopes.count == 1 ? "variable.package" :
                    (classScope == scopes.count - 1 ? "property.instance" : "variable.local")
                guard let (id, role) = binding(node, base: base) else { return }
                emit(id, role)
                // A new local is invisible in its own initializer.
                for child in node.namedChildren where child.type != "variable_declaration" && child.byteRange != id.byteRange {
                    walk(child, depth: depth + 1)
                }
                scopes[scopes.count - 1][id.text] = role
                return
            case "parameter", "parameter_with_optional_type", "variable_declaration", "catch_block":
                if let id = node.namedChildren.first(where: { $0.type == "simple_identifier" }) {
                    let role = kind == "variable_declaration" && node.parent?.type != "lambda_parameters"
                        ? "variable.local" : "variable.parameter"
                    scopes[scopes.count - 1][id.text] = role
                    emit(id, role)
                }
                if kind != "catch_block" { return }
                for child in node.namedChildren where child.type == "statements" { walk(child, depth: depth + 1) }
                return
            case "simple_identifier":
                guard let parent = node.parent else { return }
                if parent.type == "navigation_suffix" {
                    if let classScope, let receiver = parent.parent,
                       receiver.namedChild(at: 0)?.type == "this_expression",
                       receiver.namedChild(at: 1)?.byteRange == parent.byteRange,
                       let role = scopes[classScope][node.text] { emit(node, role) }
                    return
                }
                if parent.type == "value_argument", parent.namedChild(at: 0)?.byteRange == node.byteRange,
                   parent.children.contains(where: { $0.type == "=" }) { return }
                if parent.type == "call_expression", parent.namedChild(at: 0)?.byteRange == node.byteRange { return }
                if parent.type == "function_declaration" || parent.type == "identifier" || parent.type == "enum_entry" { return }
                let name = node.text
                for scope in scopes.reversed() {
                    if let role = scope[name] { emit(node, role); break }
                }
                return
            case "import_list", "package_header", "annotation", "user_type", "type_parameters", "modifiers",
                 "object_literal", "anonymous_function", "getter", "setter":
                return
            default: break
            }
            for child in node.namedChildren { walk(child, depth: depth + 1) }
        }

        predeclare(tree.rootNode, base: "variable.package")
        walk(tree.rootNode, depth: 0)
        return Task.isCancelled ? nil : tokens
    }
}
