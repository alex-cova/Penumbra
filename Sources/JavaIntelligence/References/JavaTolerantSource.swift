import Foundation

/// A file that does not parse, made usable without trusting tree-sitter's recovery.
///
/// Recovery from a syntax error can re-shape declarations far from the error (an unclosed brace swallows the members
/// after it; a stray `}` ends a class early). So nothing is read from the recovered tree where it was recovered. Each
/// error is traced up to the **member** it sits in (a field, method, constructor, initializer, nested type, or a
/// top-level type: the child of a class body or of the file), and the bytes of every such member are blanked, newlines
/// kept so every offset stays the same. What is left must parse with no error at all, or the file is not handled
/// (`nil`: it is answered on demand, as before). The declarations and references of the blanked text are the **damaged**
/// part: their answers are never stored, and a name they declare taints every identifier of that name in the sound part
/// (those are resolved on demand too).
struct JavaTolerantSource {
    /// The file's text with the damaged members blanked.
    var source: String
    var tree: JavaSyntaxTree
    /// Byte ranges (of the original text, which the blanked text shares) whose answers are not stored.
    var damaged: [Range<Int>]
    /// Names the damaged part declares or may declare.
    var taintedNames: Set<String>

    /// Parents whose children are members: the file, and every kind of type body.
    private static let memberContainers: Set<String> = [
        "program", "class_body", "interface_body", "enum_body", "enum_body_declarations", "annotation_type_body",
    ]
    /// A damaged part that is one of these changes what every name in the file means.
    private static let unhandledMembers: Set<String> = ["package_declaration", "import_declaration", "program"]
    /// Declaration nodes whose `name` is visible outside their own body.
    private static let declarationTypes: Set<String> = [
        "method_declaration", "constructor_declaration", "compact_constructor_declaration", "class_declaration",
        "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration",
        "enum_constant", "annotation_type_element_declaration",
    ]

    static func make(source: String, tree: JavaSyntaxTree) -> JavaTolerantSource? {
        // Every error and missing token, outermost first (a subtree without an error is not entered).
        var errors: [SyntaxNode] = []
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if node.isError || node.isMissing {
                errors.append(node)
                continue
            }
            if node.hasError { stack.append(contentsOf: node.children) }
        }
        guard !errors.isEmpty else { return nil }
        // The braces of the text itself must pair up. When they do not (a `{` nobody closed, a stray `}`), the parser
        // chose which block each remaining brace belongs to, and that choice is the guess this type refuses to trust.
        guard hasBalancedBraces(tree.sourceBytes) else { return nil }

        var members: [SyntaxNode] = []
        for error in errors {
            var member = error
            while let parent = member.parent, !memberContainers.contains(parent.type) { member = parent }
            guard member.parent != nil, !unhandledMembers.contains(member.type) else { return nil }
            members.append(member)
        }

        var ranges = members.map(\.byteRange).filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        // A missing token has no width: it damages the member that holds it, which has some.
        guard !ranges.isEmpty else { return nil }
        var merged: [Range<Int>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        ranges = merged

        var bytes = tree.sourceBytes
        for range in ranges where range.upperBound <= bytes.count {
            for index in range where bytes[index] != 0x0A && bytes[index] != 0x0D { bytes[index] = 0x20 }
        }
        let blanked = String(decoding: bytes, as: UTF8.self)
        guard let clean = JavaSyntaxParser().parse(blanked), !clean.rootNode.hasError else { return nil }

        var names = Set<String>()
        for member in members { collectNames(in: member, into: &names) }
        return JavaTolerantSource(source: blanked, tree: clean, damaged: ranges, taintedNames: names)
    }

    /// Whether every `{` has its `}` and none comes first, reading the text as Java: braces in comments, strings,
    /// text blocks and character literals do not count.
    static func hasBalancedBraces(_ bytes: [UInt8]) -> Bool {
        var depth = 0
        var index = 0
        let count = bytes.count
        func at(_ offset: Int) -> UInt8 { offset < count ? bytes[offset] : 0 }
        while index < count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "/") where at(index + 1) == UInt8(ascii: "/"):
                while index < count, bytes[index] != 0x0A { index += 1 }
            case UInt8(ascii: "/") where at(index + 1) == UInt8(ascii: "*"):
                index += 2
                while index < count, !(bytes[index] == UInt8(ascii: "*") && at(index + 1) == UInt8(ascii: "/")) { index += 1 }
                index += 2
            case UInt8(ascii: "\"") where at(index + 1) == UInt8(ascii: "\"") && at(index + 2) == UInt8(ascii: "\""):
                index += 3
                while index < count, !(bytes[index] == UInt8(ascii: "\"") && at(index + 1) == UInt8(ascii: "\"") && at(index + 2) == UInt8(ascii: "\"")) {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                index += 3
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                index += 1
                // A literal ends at its quote or at the end of the line (an unterminated one must not swallow the file).
                while index < count, bytes[index] != byte, bytes[index] != 0x0A { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
                index += 1
            case UInt8(ascii: "{"):
                depth += 1
                index += 1
            case UInt8(ascii: "}"):
                depth -= 1
                if depth < 0 { return false }
                index += 1
            default:
                index += 1
            }
        }
        return depth == 0
    }

    /// The names a damaged member declares, and every identifier inside an error (it may be one).
    private static func collectNames(in root: SyntaxNode, into names: inout Set<String>) {
        var stack = [(root, false)]
        while let (node, insideError) = stack.popLast() {
            let insideError = insideError || node.isError
            switch node.type {
            case "identifier", "type_identifier":
                if insideError { names.insert(node.text) }
            default:
                break
            }
            if declarationTypes.contains(node.type), let name = node.child(byFieldName: "name"), !name.isMissing {
                names.insert(name.text)
            }
            if node.type == "variable_declarator", let declaration = node.parent?.parent,
               declaration.type == "field_declaration" || declaration.type == "constant_declaration",
               let name = node.child(byFieldName: "name") {
                names.insert(name.text)
            }
            for child in node.children { stack.append((child, insideError)) }
        }
    }
}
