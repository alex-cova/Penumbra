import EditorIntelligence
import Foundation

/// Key-driven fixes for `cannot find symbol` and lossy conversions, from the compiler's own message text:
/// *Create method*, *Create local variable* and *Cast to*. Syntactic only (tree plus the message); a receiver,
/// a type the message does not name, or a tree that does not hold the node yields no action.
enum JavaCompilerCreateFixes {
    // MARK: - Create method

    private static let methodSymbol = try! NSRegularExpression(pattern: #"symbol:\s+method\s+([A-Za-z_$][\w$]*)\((.*)\)"#)

    static func createMethod(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message
        guard let match = methodSymbol.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)) else { return [] }
        let name = (message as NSString).substring(with: match.range(at: 1))
        let argumentTypes = splitTopLevel((message as NSString).substring(with: match.range(at: 2))).map(displayName)
        guard let node = node(for: diagnostic, in: text, tree: tree), node.text == name || node.type == "method_invocation",
              let call = node.type == "method_invocation" ? node : node.parent, call.type == "method_invocation",
              call.child(byFieldName: "object") == nil,
              let body = enclosingTypeBody(of: call) else { return [] }
        let inStatic = isInStaticContext(call)
        var used = Set<String>()
        let parameters = argumentTypes.map { type -> String in
            "\(type) \(parameterName(for: type, used: &used))"
        }.joined(separator: ", ")
        let memberIndent = JavaCompilerQuickFixes.indent(ofLineContaining: body.byteRange.lowerBound, in: tree, text: text) + "    "
        let signature = "private \(inStatic ? "static " : "")void \(name)(\(parameters)) {\n\(memberIndent)}"
        return [insertMember(signature, into: body, memberIndent: memberIndent, in: text, tree: tree, title: "Create method '\(name)'")]
    }

    // MARK: - Create local variable

    private static let variableSymbol = try! NSRegularExpression(pattern: #"symbol:\s+variable\s+([A-Za-z_$][\w$]*)"#)

    static func createVariable(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message
        guard let match = variableSymbol.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)) else { return [] }
        let name = (message as NSString).substring(with: match.range(at: 1))
        // Only the plain statement `name = value;`: the declaration reuses the value's type.
        guard let node = node(for: diagnostic, in: text, tree: tree), node.type == "identifier", node.text == name,
              let assignment = node.parent, assignment.type == "assignment_expression",
              assignment.child(byFieldName: "left")?.byteRange == node.byteRange,
              assignment.child(byFieldName: "operator")?.text ?? "=" == "=",
              assignment.parent?.type == "expression_statement" else { return [] }
        let at = JavaImportInserter.textPosition(forByteOffset: node.byteRange.lowerBound, in: tree.sourceBytes)
        let pos = TextPosition(line: at.line, column: at.column, utf16Offset: at.utf16Offset)
        return [CodeAction(
            title: "Create local variable '\(name)'", kind: "quickfix",
            edits: [TextEdit(range: TextRange(start: pos, end: pos), replacement: "var ")], isPreferred: true)]
    }

    // MARK: - Create field

    /// `name = value;` on an unknown name inside a class: declares a private field of the value's type when the value
    /// is a literal or `new T(...)`. A use whose type cannot be read from the tree declines.
    static func createField(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message
        guard let match = variableSymbol.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)) else { return [] }
        let name = (message as NSString).substring(with: match.range(at: 1))
        guard let node = node(for: diagnostic, in: text, tree: tree), node.type == "identifier", node.text == name,
              let assignment = node.parent, assignment.type == "assignment_expression",
              assignment.child(byFieldName: "left")?.byteRange == node.byteRange,
              assignment.child(byFieldName: "operator")?.text ?? "=" == "=",
              assignment.parent?.type == "expression_statement",
              let value = assignment.child(byFieldName: "right"), let type = literalType(of: value),
              let body = enclosingTypeBody(of: node) else { return [] }
        let memberIndent = JavaCompilerQuickFixes.indent(ofLineContaining: body.byteRange.lowerBound, in: tree, text: text) + "    "
        let modifiers = isInStaticContext(node) ? "private static" : "private"
        return [insertMember("\(modifiers) \(type) \(name);", into: body, memberIndent: memberIndent, in: text, tree: tree, title: "Create field '\(name)'")]
    }

    private static func literalType(of value: SyntaxNode) -> String? {
        let literal = value.text
        switch value.type {
        case "decimal_integer_literal", "hex_integer_literal", "octal_integer_literal", "binary_integer_literal":
            return literal.hasSuffix("L") || literal.hasSuffix("l") ? "long" : "int"
        case "decimal_floating_point_literal", "hex_floating_point_literal":
            return literal.hasSuffix("f") || literal.hasSuffix("F") ? "float" : "double"
        case "string_literal": return "String"
        case "character_literal": return "char"
        case "true", "false": return "boolean"
        case "object_creation_expression":
            guard value.child(byFieldName: "object") == nil, value.namedChildren.contains(where: { $0.type == "class_body" }) == false,
                  let type = value.child(byFieldName: "type"), type.type == "type_identifier" || type.type == "generic_type" else { return nil }
            // `new ArrayList<>()` has no type arguments to copy.
            return type.text.contains("<>") ? nil : type.text
        default: return nil
        }
    }

    // MARK: - Create class

    private static let classSymbol = try! NSRegularExpression(pattern: #"symbol:\s+class\s+([A-Za-z_$][\w$]*)\s*$"#, options: [.anchorsMatchLines])
    private static let packageDeclaration = try! NSRegularExpression(pattern: #"(?m)^[ \t]*package[ \t]+([\w.]+)[ \t]*;"#)

    /// An unknown simple type name: *Create class* (or *Create interface* after `implements`) beside the current file,
    /// in its package. A code action edits one document, so the new file goes in the action's workspace plan, which
    /// the host always previews. Nothing is offered for a qualified name, a lowercase name or a file with no URL.
    static func createClass(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree, url: URL?) -> [CodeAction] {
        let message = diagnostic.message
        guard let url, let name = firstGroup(classSymbol, in: message), name.first?.isUppercase == true,
              let node = node(for: diagnostic, in: text, tree: tree), node.type == "type_identifier", node.text == name,
              node.parent?.type != "scoped_type_identifier" else { return [] }
        var isInterface = false
        var current = node.parent
        while let candidate = current, candidate.type != "class_declaration" {
            if candidate.type == "super_interfaces" { isInterface = true }
            current = candidate.parent
        }
        let ns = text as NSString
        var package = ""
        if let match = packageDeclaration.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            package = ns.substring(with: match.range(at: 1))
        }
        let root = JavaMoveClass.sourceRoot(of: url, packageName: package).standardizedFileURL
        let target = JavaMoveClass.targetFileURL(root: root, targetPackage: package, simpleName: name)
        guard !FileManager.default.fileExists(atPath: target.path) else { return [] }
        let kind = isInterface ? "interface" : "class"
        let header = package.isEmpty ? "" : "package \(package);\n\n"
        let contents = "\(header)public \(kind) \(name) {\n}\n"
        let title = "Create \(kind) '\(name)'"
        return [CodeAction(
            title: title, kind: "quickfix", edits: [], preview: contents,
            workspacePlan: WorkspaceEditPlan(title: title, fileCreations: [(target, contents)]))]
    }

    // MARK: - Cast

    private static let lossy = try! NSRegularExpression(pattern: #"possible lossy conversion from (\w+) to (\w+)"#)

    static func castLossyConversion(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        let message = diagnostic.message
        guard let match = lossy.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)) else { return [] }
        let target = (message as NSString).substring(with: match.range(at: 2))
        let range = ProblemLocator.nsRange(for: diagnostic.range, in: text)
        guard range.length > 0, NSMaxRange(range) <= (text as NSString).length else { return [] }
        let expression = (text as NSString).substring(with: range)
        let isAtom = expression.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
        let start = TextPosition(line: diagnostic.range.start.line, column: diagnostic.range.start.column, utf16Offset: range.location)
        let end = TextPosition(line: diagnostic.range.end.line, column: diagnostic.range.end.column, utf16Offset: NSMaxRange(range))
        return [CodeAction(
            title: "Cast to '\(target)'", kind: "quickfix",
            edits: [TextEdit(range: TextRange(start: start, end: end), replacement: isAtom ? "(\(target)) \(expression)" : "(\(target)) (\(expression))")],
            isPreferred: true)]
    }

    // MARK: - Initialize variable

    private static let uninitialized = try! NSRegularExpression(pattern: #"variable ([A-Za-z_$][\w$]*) might not have been initialized"#)

    /// `int x;` read before it is assigned: gives it the type's default value.
    static func initializeVariable(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard let name = firstGroup(uninitialized, in: diagnostic.message),
              let use = node(for: diagnostic, in: text, tree: tree),
              let declarator = declarator(named: name, near: use),
              declarator.child(byFieldName: "value") == nil,
              let declaration = declarator.parent, declaration.type == "local_variable_declaration",
              let type = declaration.child(byFieldName: "type")?.text,
              let value = JavaCompilerQuickFixes.defaultReturnValue(forTypeNamed: type),
              let nameNode = declarator.child(byFieldName: "name") else { return [] }
        let at = JavaImportInserter.textPosition(forByteOffset: nameNode.byteRange.upperBound, in: tree.sourceBytes)
        let pos = TextPosition(line: at.line, column: at.column, utf16Offset: at.utf16Offset)
        return [CodeAction(
            title: "Initialize variable '\(name)'", kind: "quickfix",
            edits: [TextEdit(range: TextRange(start: pos, end: pos), replacement: " = \(value)")], isPreferred: true)]
    }

    // MARK: - Make static

    private static let nonStatic = try! NSRegularExpression(
        pattern: #"non-static (?:method|variable) ([A-Za-z_$][\w$]*)(?:\(.*\))? cannot be referenced from a static context"#)

    /// A non-static member of this class used from a static context: makes the member `static`.
    static func makeMemberStatic(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard let name = firstGroup(nonStatic, in: diagnostic.message),
              let use = node(for: diagnostic, in: text, tree: tree),
              let body = enclosingTypeBody(of: use) else { return [] }
        var member: SyntaxNode?
        for child in body.namedChildren {
            if child.type == "method_declaration", child.child(byFieldName: "name")?.text == name { member = child }
            if child.type == "field_declaration",
               child.namedChildren.contains(where: { $0.type == "variable_declarator" && $0.child(byFieldName: "name")?.text == name }) { member = child }
            if member != nil { break }
        }
        guard let member else { return [] }
        let modifiers = member.namedChildren.first { $0.type == "modifiers" }
        if modifiers?.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).contains("static") == true { return [] }
        let offset: Int
        let replacement: String
        if let modifiers {
            offset = modifiers.byteRange.upperBound
            replacement = " static"
        } else if let type = member.child(byFieldName: "type") ?? member.child(byFieldName: "type_parameters") {
            offset = type.byteRange.lowerBound
            replacement = "static "
        } else { return [] }
        let at = JavaImportInserter.textPosition(forByteOffset: offset, in: tree.sourceBytes)
        let pos = TextPosition(line: at.line, column: at.column, utf16Offset: at.utf16Offset)
        return [CodeAction(
            title: "Make '\(name)' static", kind: "quickfix",
            edits: [TextEdit(range: TextRange(start: pos, end: pos), replacement: replacement)])]
    }

    // MARK: - Remove final

    private static let assignToFinal = try! NSRegularExpression(pattern: #"cannot assign a value to (?:final )?variable ([A-Za-z_$][\w$]*)"#)

    /// An assignment to a `final` local, parameter or field of this file: removes the modifier.
    static func removeFinal(_ diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> [CodeAction] {
        guard let name = firstGroup(assignToFinal, in: diagnostic.message),
              let use = node(for: diagnostic, in: text, tree: tree) else { return [] }
        var owner: SyntaxNode?
        if let declarator = declarator(named: name, near: use) {
            owner = declarator.parent
        } else {
            var current = use.parent
            while let candidate = current, owner == nil {
                if candidate.type == "method_declaration" || candidate.type == "constructor_declaration",
                   let parameters = candidate.child(byFieldName: "parameters") {
                    owner = parameters.namedChildren.first { $0.child(byFieldName: "name")?.text == name }
                }
                current = candidate.parent
            }
        }
        guard let owner, let modifiers = owner.namedChildren.first(where: { $0.type == "modifiers" }),
              let final = modifiers.children.first(where: { $0.text == "final" }) else { return [] }
        let bytes = tree.sourceBytes
        var end = final.byteRange.upperBound
        while end < bytes.count, bytes[end] == 0x20 { end += 1 }
        let a = JavaImportInserter.textPosition(forByteOffset: final.byteRange.lowerBound, in: bytes)
        let b = JavaImportInserter.textPosition(forByteOffset: end, in: bytes)
        return [CodeAction(
            title: "Remove 'final' from '\(name)'", kind: "quickfix",
            edits: [TextEdit(
                range: TextRange(
                    start: TextPosition(line: a.line, column: a.column, utf16Offset: a.utf16Offset),
                    end: TextPosition(line: b.line, column: b.column, utf16Offset: b.utf16Offset)),
                replacement: "")])]
    }

    // MARK: - Missing semicolon

    /// `';' expected`: javac reports it where the previous token ends.
    static func insertSemicolon(_ diagnostic: Diagnostic, in text: String) -> [CodeAction] {
        guard diagnostic.message.hasPrefix("';' expected") else { return [] }
        let range = ProblemLocator.nsRange(for: diagnostic.range, in: text)
        let offset = range.length == 0 ? range.location : NSMaxRange(range)
        guard offset <= (text as NSString).length else { return [] }
        let before = (text as NSString).substring(to: offset)
        let line = before.components(separatedBy: "\n").count - 1
        let column = offset - (before as NSString).range(of: "\n", options: .backwards).upperBound
        let pos = TextPosition(line: line, column: max(0, before.contains("\n") ? column : offset), utf16Offset: offset)
        return [CodeAction(
            title: "Insert ';'", kind: "quickfix",
            edits: [TextEdit(range: TextRange(start: pos, end: pos), replacement: ";")], isPreferred: true)]
    }

    // MARK: - Helpers

    static func node(for diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> SyntaxNode? {
        let range = ProblemLocator.nsRange(for: diagnostic.range, in: text)
        let start = JavaNavigationText.utf8ByteOffset(forUTF16Offset: range.location, in: text)
        let end = max(start, JavaNavigationText.utf8ByteOffset(forUTF16Offset: NSMaxRange(range), in: text))
        var best: SyntaxNode?
        var current: SyntaxNode? = tree.rootNode
        while let node = current {
            guard node.byteRange.lowerBound <= start, node.byteRange.upperBound >= end else { break }
            best = node
            current = (0..<node.namedChildCount).compactMap { node.namedChild(at: $0) }.first {
                $0.byteRange.lowerBound <= start && $0.byteRange.upperBound >= end
            }
        }
        return best
    }

    private static func firstGroup(_ regex: NSRegularExpression, in message: String) -> String? {
        let ns = message as NSString
        guard let match = regex.firstMatch(in: message, range: NSRange(location: 0, length: ns.length)), match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    /// The nearest declarator named `name` that starts before `use`: in the enclosing method or initializer first,
    /// then among the fields of the enclosing type.
    private static func declarator(named name: String, near use: SyntaxNode) -> SyntaxNode? {
        var scopes: [SyntaxNode] = []
        var current = use.parent
        while let candidate = current {
            if ["method_declaration", "constructor_declaration", "static_initializer", "lambda_expression", "class_body"].contains(candidate.type) { scopes.append(candidate) }
            current = candidate.parent
        }
        for scope in scopes {
            var best: SyntaxNode?
            var stack = [scope]
            while let node = stack.popLast() {
                if node.type == "variable_declarator", node.child(byFieldName: "name")?.text == name,
                   node.byteRange.lowerBound <= use.byteRange.lowerBound || scope.type == "class_body",
                   (best == nil || node.byteRange.lowerBound > best!.byteRange.lowerBound) { best = node }
                if scope.type == "class_body", node.type != "class_body", node.type == "method_declaration" { continue }
                stack.append(contentsOf: node.namedChildren)
            }
            if let best { return best }
        }
        return nil
    }

    private static func enclosingTypeBody(of node: SyntaxNode) -> SyntaxNode? {
        var current = node.parent
        while let candidate = current {
            if candidate.type == "class_body" || candidate.type == "enum_body" { return candidate.type == "enum_body" ? nil : candidate }
            current = candidate.parent
        }
        return nil
    }

    private static func isInStaticContext(_ node: SyntaxNode) -> Bool {
        var current = node.parent
        while let candidate = current {
            if candidate.type == "method_declaration" || candidate.type == "constructor_declaration" || candidate.type == "static_initializer" {
                if candidate.type == "static_initializer" { return true }
                return candidate.namedChildren.first { $0.type == "modifiers" }?.text.split(separator: " ").contains("static") ?? false
            }
            if candidate.type == "class_body" { return false }
            current = candidate.parent
        }
        return false
    }

    private static func insertMember(
        _ signature: String, into body: SyntaxNode, memberIndent: String, in text: String, tree: JavaSyntaxTree, title: String
    ) -> CodeAction {
        let closing = JavaImportInserter.textPosition(forByteOffset: body.byteRange.upperBound - 1, in: tree.sourceBytes)
        let pos = TextPosition(line: closing.line, column: closing.column, utf16Offset: closing.utf16Offset)
        let bodyIndent = String(memberIndent.dropLast(4))
        let before = (text as NSString).substring(to: min(max(0, closing.utf16Offset), (text as NSString).length))
        let prefix = before.hasSuffix("\n\n") ? "" : (before.hasSuffix("{\n" ) ? "" : (before.hasSuffix("\n") ? "\n" : "\n\n"))
        let insertion = "\(prefix)\(memberIndent)\(signature)\n\(bodyIndent)"
        return CodeAction(title: title, kind: "quickfix", edits: [TextEdit(range: TextRange(start: pos, end: pos), replacement: insertion)])
    }

    /// The comma-separated parts of a type list at depth 0 (`Map<String,Integer>` stays one).
    private static func splitTopLevel(_ text: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        for character in text {
            switch character {
            case "<": depth += 1; current.append(character)
            case ">": depth -= 1; current.append(character)
            case "," where depth == 0:
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            default: current.append(character)
            }
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { parts.append(last) }
        return parts
    }

    /// `java.lang.String` → `String`; other packages stay qualified (the fix writes no import).
    private static func displayName(_ type: String) -> String {
        type.hasPrefix("java.lang.") && !type.dropFirst(10).contains(".") ? String(type.dropFirst(10)) : type
    }

    private static func parameterName(for type: String, used: inout Set<String>) -> String {
        var simple = type.split(separator: "<").first.map(String.init) ?? type
        let isArray = simple.hasSuffix("[]")
        if isArray { simple = String(simple.dropLast(2)) }
        simple = simple.split(separator: ".").last.map(String.init) ?? simple
        let base: String
        switch simple {
        case "int", "long", "short", "byte": base = isArray ? "ints" : "i"
        case "double", "float": base = isArray ? "values" : "d"
        case "boolean": base = "flag"
        case "char": base = "c"
        case "String": base = isArray ? "strings" : "s"
        default:
            guard let first = simple.first, first.isLetter else { base = "arg"; break }
            base = first.lowercased() + simple.dropFirst() + (isArray ? "s" : "")
        }
        var name = base
        var counter = 2
        while !used.insert(name).inserted { name = "\(base)\(counter)"; counter += 1 }
        return name
    }
}
