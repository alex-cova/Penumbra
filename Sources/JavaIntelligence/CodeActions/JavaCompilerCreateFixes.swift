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

    // MARK: - Helpers

    private static func node(for diagnostic: Diagnostic, in text: String, tree: JavaSyntaxTree) -> SyntaxNode? {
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
