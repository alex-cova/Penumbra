import EditorIntelligence
import Foundation

/// Shared mechanics for member-level refactorings (Pull Up, Push Down, Move Members, Extract
/// Superclass): finding the declaring type and member at a caret, reading a member with its
/// attached comments, removing it cleanly from one body and inserting it into another, and
/// checking the hazards that would change behavior or fail to compile.
enum JavaMemberRefactoring {
    static let typeNodeTypes: Set<String> = [
        "class_declaration", "interface_declaration", "enum_declaration", "record_declaration"
    ]
    struct TypeContext {
        let node: SyntaxNode
        let stub: JavaClassStub
        let url: URL
        let source: String
        let tree: JavaSyntaxTree
        let fileStubs: JavaSourceFileStubs
        let qualifiedName: String
        let packageName: String
        let context: JavaResolutionContext

        var simpleName: String { stub.simpleName }
        var bytes: [UInt8] { Array(source.utf8) }
    }

    struct MemberContext {
        let type: TypeContext
        let member: SyntaxNode
        let block: MemberBlock
    }

    /// The member at `offset` is a method or field declared directly in a class, and its type is
    /// a class or record (constructors, initializers and nested types are not members to move).
    static func member(at offset: Int, source: String, url: URL) -> MemberContext? {
        guard let tree = JavaSyntaxParser().parse(source),
              let member = enclosingMember(of: tree.node(atByteOffset: offset)),
              let typeNode = enclosingType(of: member),
              let type = typeContext(typeNode, tree: tree, source: source, url: url, at: member.startByte),
              let block = block(for: member, tree: tree, source: source) else { return nil }
        return MemberContext(type: type, member: member, block: block)
    }

    static func typeContext(
        _ typeNode: SyntaxNode, tree: JavaSyntaxTree, source: String, url: URL, at offset: Int
    ) -> TypeContext? {
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: url)
        let enclosing = JavaCompletionProvider.enclosingTypeContext(in: tree, atByteOffset: offset)
        guard let first = enclosing.qualifiedNames.first else { return nil }
        let qualified = fileStubs.packageName.isEmpty ? first : "\(fileStubs.packageName).\(first)"
        guard let stub = fileStubs.classes.first(where: { $0.qualifiedName == qualified })
            ?? fileStubs.classes.first(where: { $0.simpleName == typeNode.child(byFieldName: "name")?.text }) else { return nil }
        let context = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: offset)
        return TypeContext(
            node: typeNode, stub: stub, url: url.standardizedFileURL, source: source, tree: tree, fileStubs: fileStubs,
            qualifiedName: stub.qualifiedName, packageName: fileStubs.packageName, context: context
        )
    }

    static func enclosingMember(of node: SyntaxNode) -> SyntaxNode? {
        var current: SyntaxNode? = node
        while let candidate = current {
            if candidate.parent?.parent.map({ typeNodeTypes.contains($0.type) }) == true {
                switch candidate.type {
                case "method_declaration", "field_declaration":
                    return candidate
                case "constructor_declaration", "static_initializer", "block":
                    return nil
                default:
                    break
                }
            }
            if typeNodeTypes.contains(candidate.type) { return nil }
            current = candidate.parent
        }
        return nil
    }

    static func enclosingType(of node: SyntaxNode) -> SyntaxNode? {
        var current = node.parent
        while let candidate = current {
            if typeNodeTypes.contains(candidate.type) { return candidate }
            current = candidate.parent
        }
        return nil
    }

    /// A member at a caret (on its name, modifiers, annotation or inside its body).
    static func memberContaining(_ offset: Int, tree: JavaSyntaxTree) -> (type: SyntaxNode, member: SyntaxNode)? {
        var current: SyntaxNode? = tree.node(atByteOffset: offset)
        while let node = current {
            if node.type == "method_declaration" || node.type == "field_declaration",
               let body = node.parent, body.type == "class_body" || body.type == "interface_body" || body.type == "record_body",
               let type = body.parent, typeNodeTypes.contains(type.type) {
                return (type, node)
            }
            if typeNodeTypes.contains(node.type) { return nil }
            current = node.parent
        }
        return nil
    }

    // MARK: - Member text

    struct MemberBlock {
        let node: SyntaxNode
        let startByte: Int
        let endByte: Int
        let oldIndent: String
        /// Lines relative to the member's own indentation; the first line carries no leading indent.
        let relativeLines: [String]

        var relativeText: String { relativeLines.joined(separator: "\n") }

        func indented(by indent: String) -> String {
            relativeLines.map { $0.isEmpty ? "" : indent + $0 }.joined(separator: "\n")
        }
    }

    static func block(for member: SyntaxNode, tree: JavaSyntaxTree, source: String) -> MemberBlock? {
        let bytes = Array(source.utf8)
        guard member.endByte <= bytes.count else { return nil }
        var start = member.startByte
        // Attach directly preceding comments (Javadoc, `//` lines) that sit on their own lines.
        if let parent = member.parent {
            let siblings = parent.children
            if let index = siblings.firstIndex(where: { $0.byteRange == member.byteRange }), index > 0 {
                var commentIndex = index - 1
                while commentIndex >= 0 {
                    let sibling = siblings[commentIndex]
                    guard sibling.type == "block_comment" || sibling.type == "line_comment",
                          gapIsOnlyIndentAndOneNewline(bytes, from: sibling.endByte, to: start) else { break }
                    start = sibling.startByte
                    commentIndex -= 1
                }
            }
        }
        let lineStartOffset = lineStart(before: start, in: bytes)
        let ownLine = bytes[lineStartOffset..<start].allSatisfy({ $0 == 32 || $0 == 9 })
        let oldIndent = ownLine ? String(decoding: bytes[lineStartOffset..<start], as: UTF8.self) : ""
        var end = member.endByte
        if ownLine {
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 { end += 1 }
            if end < bytes.count, bytes[end] == 13 { end += 1 }
            if end < bytes.count, bytes[end] == 10 { end += 1 }
        }
        let begin = ownLine ? lineStartOffset : start
        let block = String(decoding: bytes[begin..<end], as: UTF8.self)
        var lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last?.isEmpty == true { lines.removeLast() }
        let trimmed = lines.map { line -> String in
            line.hasPrefix(oldIndent) ? String(line.dropFirst(oldIndent.count)) : line
        }
        return MemberBlock(node: member, startByte: begin, endByte: end, oldIndent: oldIndent, relativeLines: trimmed)
    }

    private static func gapIsOnlyIndentAndOneNewline(_ bytes: [UInt8], from start: Int, to end: Int) -> Bool {
        guard start <= end, end <= bytes.count else { return false }
        var newlines = 0
        for byte in bytes[start..<end] {
            if byte == 10 { newlines += 1 }
            else if byte != 32 && byte != 9 && byte != 13 { return false }
        }
        return newlines <= 1
    }

    static func lineStart(before offset: Int, in bytes: [UInt8]) -> Int {
        var start = min(offset, bytes.count)
        while start > 0, bytes[start - 1] != 10 { start -= 1 }
        return start
    }

    // MARK: - Inserting into a type body

    /// The edit that appends `relativeText` as a member of `typeNode`, indented to the type's
    /// existing member indentation (or one level deeper than its closing brace).
    static func insertionEdit(
        into typeNode: SyntaxNode, tree: JavaSyntaxTree, source: String, relativeText: String
    ) -> TextEdit? {
        let bytes = Array(source.utf8)
        guard let body = typeNode.child(byFieldName: "body")
                ?? typeNode.namedChildren.first(where: { $0.type == "class_body" || $0.type == "interface_body" || $0.type == "enum_body" || $0.type == "record_body" }),
              body.namedChildCount >= 0, body.endByte > body.startByte, body.endByte <= bytes.count else { return nil }
        let close = body.endByte - 1
        guard bytes[close] == UInt8(ascii: "}") else { return nil }
        let closeLineStart = lineStart(before: close, in: bytes)
        let beforeClose = bytes[closeLineStart..<close]
        let ownLine = beforeClose.allSatisfy { $0 == 32 || $0 == 9 }
        let typeLineStart = lineStart(before: typeNode.startByte, in: bytes)
        let classIndent = String(decoding: bytes[typeLineStart..<typeNode.startByte].prefix { $0 == 32 || $0 == 9 }, as: UTF8.self)
        var indent = classIndent + "    "
        if ownLine {
            // Reuse an existing member's indentation when the body has one.
            let searchStart = body.startByte + 1
            if let firstLine = firstContentLine(in: searchStart..<close, bytes: bytes),
               bytes[firstLine..<lineEnd(from: firstLine, in: bytes)].allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) == false {
                var lineStartOffset = firstLine
                while lineStartOffset > 0, bytes[lineStartOffset - 1] != 10 { lineStartOffset -= 1 }
                let leading = bytes[lineStartOffset..<firstLine]
                if leading.allSatisfy({ $0 == 32 || $0 == 9 }) {
                    indent = String(decoding: leading, as: UTF8.self)
                }
            }
            let member = indented(relativeText, by: indent) + "\n"
            let start = closeLineStart
            let range = textRange(for: start..<start, in: source)
            return TextEdit(range: range, replacement: member)
        }
        let member = indented(relativeText, by: indent)
        let replacement = "\n" + member + "\n" + classIndent
        let range = textRange(for: close..<close, in: source)
        return TextEdit(range: range, replacement: replacement)
    }

    static func indented(_ text: String, by indent: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : indent + $0 }
            .joined(separator: "\n")
    }

    private static func firstContentLine(in range: Range<Int>, bytes: [UInt8]) -> Int? {
        var index = range.lowerBound
        while index < range.upperBound {
            if bytes[index] == 10 { index += 1; continue }
            if bytes[index] == 32 || bytes[index] == 9 || bytes[index] == 13 { index += 1; continue }
            return index
        }
        return nil
    }

    private static func lineEnd(from offset: Int, in bytes: [UInt8]) -> Int {
        var index = offset
        while index < bytes.count, bytes[index] != 10, bytes[index] != 13 { index += 1 }
        return index
    }

    static func textRange(for byteRange: Range<Int>, in source: String) -> EditorIntelligence.TextRange {
        JavaNavigationText.textRange(for: byteRange, in: source)
    }

    static func deletionEdit(for block: MemberBlock, source: String) -> TextEdit {
        TextEdit(range: textRange(for: block.startByte..<block.endByte, in: source), replacement: "")
    }

    static func entry(
        url: URL, edit: TextEdit, source: String, oldText: String, description: String
    ) -> WorkspaceEditPlanEntry {
        JavaRefactoringText.planEntry(
            url: url.standardizedFileURL, byteRange: byteRange(for: edit.range, in: source), oldText: oldText,
            newText: edit.replacement, source: source, description: description
        )
    }

    static func byteRange(for range: EditorIntelligence.TextRange, in source: String) -> Range<Int> {
        let lower = JavaNavigationText.utf8ByteOffset(forUTF16Offset: range.start.utf16Offset, in: source)
        let upper = JavaNavigationText.utf8ByteOffset(forUTF16Offset: range.end.utf16Offset, in: source)
        return lower..<max(lower, upper)
    }

    // MARK: - Modifiers and names

    static func modifierTokens(of node: SyntaxNode) -> Set<String> {
        Set(node.firstNamedChild(ofType: "modifiers")?.children.map(\.type) ?? [])
    }

    static func annotations(of node: SyntaxNode) -> [String] {
        (node.firstNamedChild(ofType: "modifiers")?.children ?? [])
            .filter { $0.type == "marker_annotation" || $0.type == "annotation" }
            .map(\.text)
    }

    static func hasOverride(_ node: SyntaxNode) -> Bool {
        annotations(of: node).contains { $0.trimmingCharacters(in: .whitespaces) == "@Override" }
    }

    static func memberNames(of node: SyntaxNode) -> [String] {
        switch node.type {
        case "method_declaration":
            return node.child(byFieldName: "name").map { [$0.text] } ?? []
        case "field_declaration":
            return node.namedChildren(ofType: "variable_declarator").compactMap { $0.child(byFieldName: "name")?.text }
        default:
            return []
        }
    }

    static func methodSignature(of node: SyntaxNode) -> (name: String, keys: [String])? {
        guard node.type == "method_declaration", let name = node.child(byFieldName: "name")?.text else { return nil }
        return (name, JavaTypeKeys.keys(of: node))
    }

    static func sameMember(_ candidate: SyntaxNode, as member: SyntaxNode) -> Bool {
        if member.type == "method_declaration" {
            guard let lhs = methodSignature(of: member), let rhs = methodSignature(of: candidate) else { return false }
            return lhs.name == rhs.name && lhs.keys == rhs.keys
        }
        if member.type == "field_declaration" {
            let names = Set(memberNames(of: candidate))
            return !names.isDisjoint(with: memberNames(of: member))
        }
        return false
    }

    /// Members declared directly in `typeNode` that conflict (same name) with `member`.
    static func conflictingMember(with member: SyntaxNode, name: String, in typeNode: SyntaxNode) -> SyntaxNode? {
        guard let body = typeNode.child(byFieldName: "body") else { return nil }
        for candidate in body.namedChildren where candidate.byteRange != member.byteRange {
            if member.type == "method_declaration" {
                guard candidate.type == "method_declaration",
                      let lhs = methodSignature(of: candidate), let rhs = methodSignature(of: member) else { continue }
                if lhs.name == rhs.name && lhs.keys == rhs.keys { return candidate }
            } else if member.type == "field_declaration" {
                if candidate.type != "field_declaration" { continue }
                if !Set(memberNames(of: candidate)).isDisjoint(with: memberNames(of: member)) { return candidate }
            }
        }
        return nil
    }

    // MARK: - Safety checks

    /// Private fields and methods declared in `typeNode` (anything a moved member may no longer
    /// reach once it lives in another type).
    static func privateMemberNames(in typeNode: SyntaxNode) -> Set<String> {
        guard let body = typeNode.child(byFieldName: "body") else { return [] }
        var names = Set<String>()
        for member in body.namedChildren where member.type == "method_declaration" || member.type == "field_declaration" {
            guard modifierTokens(of: member).contains("private"), !hasOverride(member) else { continue }
            names.formUnion(memberNames(of: member))
        }
        return names
    }

    static func identifiers(in text: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: #"[A-Za-z_$][\w$]*"#) else { return [] }
        let ns = text as NSString
        return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) })
    }

    /// Words that would change meaning or stop compiling when a member moves to another type.
    static func moveHazards(
        member: SyntaxNode, from typeNode: SyntaxNode, targetTypeNames: Set<String>? = nil
    ) -> [String] {
        let text = member.text
        let ids = identifiers(in: text)
        var problems: [String] = []
        let privateNames = privateMemberNames(in: typeNode).intersection(ids)
        if !privateNames.isEmpty {
            problems.append("uses private member\(privateNames.count == 1 ? "" : "s") \(privateNames.sorted().joined(separator: ", "))")
        }
        if member.type == "method_declaration" {
            let tokens = modifierTokens(of: member)
            if tokens.contains("private") { problems.append("is private") }
            if hasOverride(member) { problems.append("is an override") }
            if text.range(of: #"\bsuper\b"#, options: .regularExpression) != nil { problems.append("uses super") }
        }
        if member.type == "field_declaration" {
            if modifierTokens(of: member).contains("private") { problems.append("is private") }
            if let initializer = member.namedChildren(ofType: "variable_declarator").compactMap({ $0.child(byFieldName: "value") }).first {
                if !literalOnly(initializer) && !modifierTokens(of: member).contains("final") {
                    problems.append("has a non-constant initializer")
                }
            }
        }
        let enclosingTypeParameters = Set((typeNode.firstNamedChild(ofType: "type_parameters")?.namedChildren ?? []).compactMap {
            $0.firstNamedChild(ofType: "type_identifier")?.text ?? $0.namedChild(at: 0)?.text
        })
        if !enclosingTypeParameters.isEmpty {
            let used = enclosingTypeParameters.intersection(ids)
            let allowed = targetTypeNames ?? []
            let missing = used.subtracting(allowed).subtracting(methodOwnTypeParameters(member))
            if !missing.isEmpty {
                problems.append("uses type parameter\(missing.count == 1 ? "" : "s") \(missing.sorted().joined(separator: ", "))")
            }
        }
        return problems
    }

    private static func methodOwnTypeParameters(_ member: SyntaxNode) -> Set<String> {
        guard member.type == "method_declaration" else { return [] }
        return Set((member.firstNamedChild(ofType: "type_parameters")?.namedChildren ?? []).compactMap {
            $0.firstNamedChild(ofType: "type_identifier")?.text ?? $0.namedChild(at: 0)?.text
        })
    }

    private static func literalOnly(_ node: SyntaxNode) -> Bool {
        switch node.type {
        case "decimal_integer_literal", "hex_integer_literal", "octal_integer_literal", "binary_integer_literal",
             "decimal_floating_point_literal", "hex_floating_point_literal", "string_literal", "character_literal",
             "true", "false", "null_literal", "unary_expression":
            if node.type == "unary_expression" {
                return node.namedChildren.allSatisfy(literalOnly) && node.namedChildCount == 1
            }
            return true
        case "field_access":
            // Constants such as Integer.MAX_VALUE or SomeEnum.VALUE.
            return true
        case "binary_expression":
            return node.namedChildren.allSatisfy(literalOnly)
        case "parenthesized_expression":
            return node.namedChildren.allSatisfy(literalOnly)
        default:
            return false
        }
    }

    static func typeParametersText(of typeNode: SyntaxNode) -> String {
        typeNode.firstNamedChild(ofType: "type_parameters")?.text ?? ""
    }

    static func typeParameterNames(of typeNode: SyntaxNode) -> [String] {
        (typeNode.firstNamedChild(ofType: "type_parameters")?.namedChildren ?? []).compactMap {
            $0.firstNamedChild(ofType: "type_identifier")?.text ?? $0.namedChild(at: 0)?.text
        }
    }

    static func packageDeclarationRange(in tree: JavaSyntaxTree) -> Range<Int>? {
        tree.rootNode.namedChildren.first(where: { $0.type == "package_declaration" })?.byteRange
    }

    static func resolveTypeName(_ type: JavaTypeRef, context: JavaResolutionContext, index: JavaIndex) async -> String? {
        let resolved = await JavaTypeResolver.resolve(type, context: context, index: index)
        return resolved.erasedQualifiedName
    }

    static func environmentPlanEntry(
        url: URL, source: String, range: Range<Int>, oldText: String, newText: String, description: String
    ) -> WorkspaceEditPlanEntry {
        JavaRefactoringText.planEntry(
            url: url.standardizedFileURL, byteRange: range, oldText: oldText, newText: newText,
            source: source, description: description
        )
    }
}
