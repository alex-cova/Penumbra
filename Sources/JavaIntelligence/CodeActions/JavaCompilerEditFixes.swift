import EditorIntelligence
import Foundation

/// Key-driven fixes that edit code the file already has, from the compiler's message and the tree: *Remove '@Override'*,
/// *Remove unreachable statement*, *Replace with assignment*, *Change type* (of a variable or a return type), *Add method
/// body* and *Remove catch clause*. Each declines when the shape is not exactly the one it knows.
enum JavaCompilerEditFixes {
    // MARK: - Remove @Override

    static func removeOverride(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard let start = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree) else { return [] }
        var annotation: SyntaxNode? = start
        while let node = annotation, node.type != "marker_annotation", node.type != "annotation" { annotation = node.parent }
        guard let annotation, annotation.text == "@Override" else { return [] }
        return [action("Remove '@Override'", deletingLinesOf: annotation, tree: tree)]
    }

    // MARK: - Remove unreachable statement

    static func removeUnreachable(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard var node = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree) else { return [] }
        while let parent = node.parent, parent.type != "block", parent.type != "switch_block_statement_group" { node = parent }
        guard let parent = node.parent, parent.type == "block" || parent.type == "switch_block_statement_group" else { return [] }
        return [action("Remove unreachable statement", deletingLinesOf: node, tree: tree)]
    }

    // MARK: - Replace with assignment

    private static let alreadyDefined = try! NSRegularExpression(pattern: #"variable ([A-Za-z_$][\w$]*) is already defined"#)

    /// `int x = 2;` when `int x` is already declared in the method: drops the type, leaving `x = 2;`.
    static func replaceWithAssignment(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard let name = firstGroup(alreadyDefined, in: diagnostic.message),
              let found = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree),
              let node = nameNode(of: found),
              node.type == "identifier", node.text == name,
              let declarator = node.parent, declarator.type == "variable_declarator", declarator.child(byFieldName: "value") != nil,
              let declaration = declarator.parent, declaration.type == "local_variable_declaration",
              declaration.namedChildren.filter({ $0.type == "variable_declarator" }).count == 1,
              let type = declaration.child(byFieldName: "type")?.text, type != "var" else { return [] }
        // The earlier declaration must have the same type, or the assignment would mean something else.
        var scope: SyntaxNode? = declaration.parent
        while let candidate = scope, candidate.type != "method_declaration", candidate.type != "constructor_declaration",
              candidate.type != "lambda_expression" { scope = candidate.parent }
        guard let scope else { return [] }
        var earlier: SyntaxNode?
        var stack = [scope]
        while let current = stack.popLast() {
            if current.type == "variable_declarator", current.child(byFieldName: "name")?.text == name,
               current.byteRange.lowerBound < declarator.byteRange.lowerBound,
               earlier == nil || current.byteRange.lowerBound > earlier!.byteRange.lowerBound { earlier = current }
            stack.append(contentsOf: current.namedChildren)
        }
        guard let earlierDeclaration = earlier?.parent, earlierDeclaration.child(byFieldName: "type")?.text == type else { return [] }
        let range = declaration.byteRange.lowerBound..<node.byteRange.lowerBound
        return [CodeAction(
            title: "Replace with assignment to '\(name)'", kind: "quickfix",
            edits: [edit(range, "", tree: tree)], isPreferred: true)]
    }

    // MARK: - Change type

    private static let inconvertible = try! NSRegularExpression(pattern: #"^incompatible types: (.+) cannot be converted to (.+)$"#)

    /// `int n = "text";` or `return 5;` in a `String` method: gives the variable or the method the expression's type.
    static func changeType(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message.replacingOccurrences(of: "\n", with: " ")
        guard let match = inconvertible.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)),
              let node = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree) else { return [] }
        var found = (message as NSString).substring(with: match.range(at: 1))
        // The warm server spells types in full; `java.lang` is never written.
        if found.hasPrefix("java.lang."), !found.dropFirst(10).contains(".") { found = String(found.dropFirst(10)) }
        guard isPlainType(found), found != "void" else { return [] }
        // The node found by range is the expression, or a leaf of it: climb to the one whose parent is the holder.
        var expression = node
        while let parent = expression.parent, parent.type != "variable_declarator", parent.type != "return_statement" { expression = parent }
        guard let holder = expression.parent else { return [] }
        if holder.type == "variable_declarator", holder.child(byFieldName: "value")?.byteRange == expression.byteRange,
           let declaration = holder.parent, declaration.type == "local_variable_declaration" || declaration.type == "field_declaration",
           declaration.namedChildren.filter({ $0.type == "variable_declarator" }).count == 1,
           let type = declaration.child(byFieldName: "type"), type.text != "var", let name = holder.child(byFieldName: "name")?.text {
            return [CodeAction(
                title: "Change type of '\(name)' to '\(found)'", kind: "quickfix",
                edits: [edit(type.byteRange, found, tree: tree)])]
        }
        if holder.type == "return_statement" {
            var method: SyntaxNode? = holder
            while let candidate = method, candidate.type != "method_declaration", candidate.type != "lambda_expression" { method = candidate.parent }
            if let method, method.type == "method_declaration", let type = method.child(byFieldName: "type"),
               let name = method.child(byFieldName: "name")?.text {
                return [CodeAction(
                    title: "Change return type of '\(name)' to '\(found)'", kind: "quickfix",
                    edits: [edit(type.byteRange, found, tree: tree)])]
            }
        }
        return []
    }

    /// A type a declaration can carry as written: no capture or intersection text from the compiler.
    private static func isPlainType(_ text: String) -> Bool {
        !text.isEmpty && !text.contains("<null>") && !text.contains("capture") && !text.contains("&") && !text.contains("INT#")
            && text.allSatisfy { $0.isLetter || $0.isNumber || "_$.<>[], ?".contains($0) }
    }

    // MARK: - Add method body

    static func addMethodBody(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard var node = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree) else { return [] }
        while node.type != "method_declaration" { guard let parent = node.parent else { return [] }; node = parent }
        guard node.child(byFieldName: "body") == nil, let semicolon = node.children.last, semicolon.type == ";" else { return [] }
        let type = node.child(byFieldName: "type")?.text ?? "void"
        let indent = JavaCompilerQuickFixes.indent(ofLineContaining: node.byteRange.lowerBound, in: tree, text: text)
        let body: String
        if type == "void" {
            body = " {\n\(indent)}"
        } else {
            guard let value = JavaCompilerQuickFixes.defaultReturnValue(forTypeNamed: type) else { return [] }
            body = " {\n\(indent)    return \(value);\n\(indent)}"
        }
        return [CodeAction(
            title: "Add method body", kind: "quickfix", edits: [edit(semicolon.byteRange, body, tree: tree)], isPreferred: true)]
    }

    // MARK: - Remove catch clause

    static func removeCatch(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard var node = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree) else { return [] }
        while node.type != "catch_clause" { guard let parent = node.parent else { return [] }; node = parent }
        guard let tryStatement = node.parent, tryStatement.type == "try_statement" || tryStatement.type == "try_with_resources_statement" else { return [] }
        let siblings = tryStatement.children
        let handlers = siblings.filter { $0.type == "catch_clause" || $0.type == "finally_clause" }
        guard handlers.count > 1, let index = siblings.firstIndex(where: { $0.byteRange == node.byteRange }), index > 0 else { return [] }
        let previous = siblings[index - 1]
        return [CodeAction(
            title: "Remove catch clause", kind: "quickfix",
            edits: [edit(previous.byteRange.upperBound..<node.byteRange.upperBound, "", tree: tree)])]
    }

    // MARK: - Wrong argument list

    private static let applyPattern = try! NSRegularExpression(
        pattern: #"cannot be applied to given types;\s*required:\s*(.*?)\s*found:\s*(.*?)\s*reason:"#, options: [.dotMatchesLineSeparators])

    /// A call whose argument count is off by a missing or extra tail: fixes the call, never the declaration (other callers
    /// would break). Only when the arguments that are there match the leading parameter types.
    static func fixArgumentCount(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message
        guard let match = applyPattern.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)),
              var node = JavaCompilerCreateFixes.node(for: diagnostic, in: text, tree: tree) else { return [] }
        let required = typeList((message as NSString).substring(with: match.range(at: 1)))
        let found = typeList((message as NSString).substring(with: match.range(at: 2)))
        let callTypes: Set<String> = ["method_invocation", "object_creation_expression", "explicit_constructor_invocation"]
        while !callTypes.contains(node.type) || node.children.first(where: { $0.type == "argument_list" }) == nil {
            guard let parent = node.parent else { return [] }
            node = parent
        }
        guard let list = node.children.first(where: { $0.type == "argument_list" }) else { return [] }
        let arguments = list.namedChildren.filter { $0.type != "line_comment" && $0.type != "block_comment" }
        guard arguments.count == found.count, found != required else { return [] }
        if found.count > required.count, Array(found.prefix(required.count)) == required {
            let extra = found.count - required.count
            let start = required.isEmpty ? list.byteRange.lowerBound + 1 : arguments[required.count - 1].byteRange.upperBound
            let end = required.isEmpty ? list.byteRange.upperBound - 1 : arguments.last!.byteRange.upperBound
            return [CodeAction(
                title: extra == 1 ? "Remove extra argument" : "Remove \(extra) extra arguments", kind: "quickfix",
                edits: [edit(start..<end, "", tree: tree)])]
        }
        if found.count < required.count, Array(required.prefix(found.count)) == found {
            let missing = Array(required.dropFirst(found.count))
            let values = missing.compactMap { JavaCompilerQuickFixes.defaultReturnValue(forTypeNamed: $0) }
            guard values.count == missing.count else { return [] }
            let joined = values.joined(separator: ", ")
            let at = list.byteRange.upperBound - 1
            return [CodeAction(
                title: missing.count == 1 ? "Add missing argument" : "Add \(missing.count) missing arguments", kind: "quickfix",
                edits: [edit(at..<at, found.isEmpty ? joined : ", " + joined, tree: tree)])]
        }
        return []
    }

    /// `int,java.lang.String` or `no arguments` as simple type names, split at the top level.
    private static func typeList(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "no arguments" { return [] }
        var parts: [String] = []
        var depth = 0
        var current = ""
        for character in trimmed {
            switch character {
            case "<": depth += 1; current.append(character)
            case ">": depth -= 1; current.append(character)
            case "," where depth == 0: parts.append(current); current = ""
            default: current.append(character)
            }
        }
        parts.append(current)
        return parts.map { part in
            let type = part.trimmingCharacters(in: .whitespaces)
            return type.hasPrefix("java.lang.") && !type.dropFirst(10).contains(".") ? String(type.dropFirst(10)) : type
        }
    }

    // MARK: - Access

    private static let privateAccess = try! NSRegularExpression(pattern: #"^([A-Za-z_$][\w$]*)(?:\(.*\))? has private access in ([A-Za-z_$][\w$]*)$"#)

    /// `x has private access in Box` where `Box` is declared in this file: makes the member `public`.
    static func makePublic(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message.replacingOccurrences(of: "\n", with: " ")
        guard let match = privateAccess.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)) else { return [] }
        let name = (message as NSString).substring(with: match.range(at: 1))
        let owner = (message as NSString).substring(with: match.range(at: 2))
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if ["class_declaration", "enum_declaration", "record_declaration", "interface_declaration"].contains(node.type),
               node.child(byFieldName: "name")?.text == owner, let body = node.child(byFieldName: "body") {
                for member in body.namedChildren {
                    let declares = (member.type == "method_declaration" || member.type == "constructor_declaration")
                        && member.child(byFieldName: "name")?.text == name
                        || member.type == "field_declaration" && member.namedChildren.contains {
                            $0.type == "variable_declarator" && $0.child(byFieldName: "name")?.text == name }
                    guard declares, let modifiers = member.namedChildren.first(where: { $0.type == "modifiers" }),
                          let keyword = modifiers.children.first(where: { $0.text == "private" }) else { continue }
                    return [CodeAction(
                        title: "Make '\(name)' public", kind: "quickfix", edits: [edit(keyword.byteRange, "public", tree: tree)])]
                }
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return []
    }

    // MARK: - Abstract instantiation

    private static let abstractInstantiation = try! NSRegularExpression(pattern: #"^([A-Za-z_$][\w$.]*) is abstract; cannot be instantiated"#)

    /// `new Shape()` where `Shape` is an abstract class of this file: drops its `abstract`.
    static func makeNotAbstract(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard let qualified = firstGroup(abstractInstantiation, in: diagnostic.message) else { return [] }
        let name = String(qualified.split(separator: ".").last ?? Substring(qualified))
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "class_declaration", node.child(byFieldName: "name")?.text == name,
               let modifiers = node.namedChildren.first(where: { $0.type == "modifiers" }),
               let keyword = modifiers.children.first(where: { $0.text == "abstract" }) {
                let bytes = tree.sourceBytes
                var end = keyword.byteRange.upperBound
                while end < bytes.count, bytes[end] == 0x20 { end += 1 }
                return [CodeAction(
                    title: "Make '\(name)' not abstract", kind: "quickfix", edits: [edit(keyword.byteRange.lowerBound..<end, "", tree: tree)])]
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return []
    }

    // MARK: - Public class in the wrong file

    private static let wrongFile = try! NSRegularExpression(pattern: #"^(?:class|interface|enum|record) ([A-Za-z_$][\w$]*) is public, should be declared in a file named"#)

    /// Renames the class (its declaration, constructors and every use in this file) to the file's own name.
    static func renameToFileName(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree, url: URL?) -> [CodeAction] {
        guard let old = firstGroup(wrongFile, in: diagnostic.message), let url else { return [] }
        let new = url.deletingPathExtension().lastPathComponent
        guard !new.isEmpty, new != old, new.first.map({ $0.isLetter || $0 == "_" }) == true,
              new.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }) else { return [] }
        var edits: [TextEdit] = []
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if (node.type == "identifier" || node.type == "type_identifier"), node.text == old { edits.append(edit(node.byteRange, new, tree: tree)) }
            stack.append(contentsOf: node.children)
        }
        guard !edits.isEmpty else { return [] }
        edits.sort { $0.range.start.utf16Offset < $1.range.start.utf16Offset }
        return [CodeAction(title: "Rename class '\(old)' to '\(new)'", kind: "quickfix", edits: edits)]
    }

    // MARK: - Helpers

    /// The declared name for whichever node the compiler's range resolved to: the identifier itself, its declarator, or a
    /// whole single-declarator declaration (the warm server reports the declaration's span).
    private static func nameNode(of node: SyntaxNode) -> SyntaxNode? {
        switch node.type {
        case "identifier": return node
        case "variable_declarator": return node.child(byFieldName: "name")
        case "local_variable_declaration":
            let declarators = node.namedChildren.filter { $0.type == "variable_declarator" }
            return declarators.count == 1 ? declarators[0].child(byFieldName: "name") : nil
        default: return nil
        }
    }

    private static func firstGroup(_ regex: NSRegularExpression, in message: String) -> String? {
        let ns = message as NSString
        guard let match = regex.firstMatch(in: message, range: NSRange(location: 0, length: ns.length)), match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    private static func edit(_ bytes: Range<Int>, _ replacement: String, tree: JavaSyntaxTree) -> TextEdit {
        let a = JavaImportInserter.textPosition(forByteOffset: bytes.lowerBound, in: tree.sourceBytes)
        let b = JavaImportInserter.textPosition(forByteOffset: bytes.upperBound, in: tree.sourceBytes)
        return TextEdit(
            range: TextRange(
                start: TextPosition(line: a.line, column: a.column, utf16Offset: a.utf16Offset),
                end: TextPosition(line: b.line, column: b.column, utf16Offset: b.utf16Offset)),
            replacement: replacement)
    }

    /// Deletes `node`; when it is alone on its lines, the lines go too (indent and line break).
    private static func action(_ title: String, deletingLinesOf node: SyntaxNode, tree: JavaSyntaxTree) -> CodeAction {
        let bytes = tree.sourceBytes
        var start = node.byteRange.lowerBound
        var end = node.byteRange.upperBound
        var lineStart = start
        while lineStart > 0, bytes[lineStart - 1] != 0x0A { lineStart -= 1 }
        var lineEnd = end
        while lineEnd < bytes.count, bytes[lineEnd] == 0x20 || bytes[lineEnd] == 0x09 { lineEnd += 1 }
        let onlyIndentBefore = bytes[lineStart..<start].allSatisfy { $0 == 0x20 || $0 == 0x09 }
        if onlyIndentBefore, lineEnd < bytes.count, bytes[lineEnd] == 0x0A {
            start = lineStart
            end = lineEnd + 1
        } else {
            while end < bytes.count, bytes[end] == 0x20 { end += 1 }
        }
        return CodeAction(title: title, kind: "quickfix", edits: [edit(start..<end, "", tree: tree)])
    }
}
