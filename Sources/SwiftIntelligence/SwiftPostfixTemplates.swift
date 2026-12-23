import EditorIntelligence
import Foundation

/// `expr.if` → `if expr { … }` and the rest. Text only: nothing about the expression's type is
/// asked for, so a template is offered for any expression, and one that does not fit is left to
/// the compiler.
public enum SwiftPostfixTemplates {
    struct Template: Sendable {
        var key: String
        var detail: String
        /// Makes a statement, so it is offered only where the expression starts one.
        var isStatement = true
        /// (expression, parenthesized expression, a name for it, indentation, one level in)
        var body: @Sendable (String, String, String, String, String) -> String
    }

    static let templates: [Template] = [
        Template(key: "if", detail: "if expr { }") { e, _, _, i, n in "if \(e) {\n\(n)$0\n\(i)}" },
        Template(key: "guard", detail: "guard expr else { }") { e, _, _, i, n in "guard \(e) else {\n\(n)${0:return}\n\(i)}" },
        Template(key: "iflet", detail: "if let name = expr { }") { e, _, v, i, n in "if let ${1:\(v)} = \(e) {\n\(n)$0\n\(i)}" },
        Template(key: "guardlet", detail: "guard let name = expr else { }") { e, _, v, i, n in "guard let ${1:\(v)} = \(e) else {\n\(n)${0:return}\n\(i)}" },
        Template(key: "nil", detail: "if expr == nil { }") { _, p, _, i, n in "if \(p) == nil {\n\(n)$0\n\(i)}" },
        Template(key: "nn", detail: "if expr != nil { }") { _, p, _, i, n in "if \(p) != nil {\n\(n)$0\n\(i)}" },
        Template(key: "not", detail: "!expr", isStatement: false) { _, p, _, _, _ in "!\(p)$0" },
        Template(key: "let", detail: "let name = expr") { e, _, v, _, _ in "let ${1:\(v)} = \(e)$0" },
        Template(key: "var", detail: "var name = expr") { e, _, v, _, _ in "var ${1:\(v)} = \(e)$0" },
        Template(key: "for", detail: "for item in expr { }") { e, _, v, i, n in "for ${1:\(element(of: v))} in \(e) {\n\(n)$0\n\(i)}" },
        Template(key: "while", detail: "while expr { }") { e, _, _, i, n in "while \(e) {\n\(n)$0\n\(i)}" },
        Template(key: "switch", detail: "switch expr { }") { e, _, _, i, n in "switch \(e) {\n\(i)case $0:\n\(n)break\n\(i)}" },
        Template(key: "return", detail: "return expr") { e, _, _, _, _ in "return \(e)$0" },
        Template(key: "print", detail: "print(expr)") { e, _, _, _, _ in "print(\(e))$0" },
        Template(key: "par", detail: "(expr)", isStatement: false) { e, _, _, _, _ in "(\(e))$0" },
        Template(key: "try", detail: "try expr", isStatement: false) { e, _, _, _, _ in "try \(e)$0" },
        Template(key: "await", detail: "await expr", isStatement: false) { e, _, _, _, _ in "await \(e)$0" }
    ]

    public static var keys: [String] { templates.map(\.key) }

    /// - Parameters:
    ///   - dot: the byte offset of the dot before the word being typed.
    static func items(parsed: SwiftParsed, dot: Int, context: CompletionContext, source: String) -> [CompletionItem] {
        let bytes = parsed.text.utf8
        guard dot > 0, dot < bytes.count, !isSpace(bytes[dot - 1]) else { return [] }
        var start = SwiftSite.chain(endingAt: dot, parsed: parsed).start
        guard start >= 0, start < dot else { return [] }
        // `try load().let` keeps its `try`.
        for keyword in ["await", "try"] {
            let word = Array((keyword + " ").utf8)
            if start >= word.count, Array(bytes[start - word.count..<start]) == word { start -= word.count }
        }
        let expression = String(decoding: bytes[start..<dot], as: UTF8.self)
        guard !expression.isEmpty else { return [] }

        var before = start
        while before > 0, bytes[before - 1] == 0x20 || bytes[before - 1] == 0x09 { before -= 1 }
        let startsStatement = before == 0 || [0x0A, 0x7B, 0x7D, 0x3B].contains(bytes[before - 1])

        var lineStart = start
        while lineStart > 0, bytes[lineStart - 1] != 0x0A { lineStart -= 1 }
        var lineText = lineStart
        while lineText < start, bytes[lineText] == 0x20 || bytes[lineText] == 0x09 { lineText += 1 }
        let indentation = String(decoding: bytes[lineStart..<lineText], as: UTF8.self)
        let inner = indentation + (indentation.contains("\t") ? "\t" : "    ")

        let simple = expression.allSatisfy { $0.isLetter || $0.isNumber || "_.()?!".contains($0) }
        let wrapped = simple ? expression : "(\(expression))"
        let edit = TextEdit(
            range: EditorIntelligence.TextRange(
                start: parsed.text.position(atByte: start), end: parsed.text.position(atByte: dot + 1)),
            replacement: "")
        return templates.filter { startsStatement || !$0.isStatement }.map { template in
            CompletionItem(
                label: template.key,
                // `$` starts a tab stop in a snippet, and `$0` is a closure's argument here.
                insertText: template.body(
                    escaped(expression), escaped(wrapped), name(for: expression), indentation, inner),
                kind: .snippet, range: context.range, source: source, filterText: template.key,
                detail: template.detail, insertTextIsSnippet: true, additionalEdits: [edit], priority: 4,
                allowsAutoInsert: false
            )
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "$", with: "$$")
    }

    /// `user.name` → `name`, `makeStore()` → `store`, anything else → `value`.
    static func name(for expression: String) -> String {
        var text = Substring(expression)
        for keyword in ["try ", "await "] where text.hasPrefix(keyword) { text = text.dropFirst(keyword.count) }
        if text.hasSuffix(")"), let open = text.firstIndex(of: "(") { text = text[..<open] }
        var name = String(text.split(separator: ".").last ?? "").filter { $0.isLetter || $0.isNumber || $0 == "_" }
        let verbs = ["make", "get", "fetch", "load", "current"]
        if verbs.contains(name) { return "value" }
        for verb in verbs where name.hasPrefix(verb) {
            let rest = name.dropFirst(verb.count)
            if rest.first?.isUppercase == true { name = rest.prefix(1).lowercased() + rest.dropFirst() }
        }
        guard let first = name.first, first.isLetter || first == "_" else { return "value" }
        return first.lowercased() + name.dropFirst()
    }

    private static func element(of collection: String) -> String {
        if collection.hasSuffix("ies"), collection.count > 3 { return collection.dropLast(3) + "y" }
        if collection.hasSuffix("s"), !collection.hasSuffix("ss"), collection.count > 1 {
            return String(collection.dropLast())
        }
        return "item"
    }
}
