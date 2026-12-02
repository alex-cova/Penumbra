import Foundation

/// The part of Change Method Signature that edits a method's *header*: return type, access level and `throws`
/// clause. Each is applied to every member of the override family, and the call sites it can break are counted so
/// the plan can warn about them.
extension JavaChangeSignature {
    /// One text replacement inside a declaration's header (an empty `range` inserts).
    struct HeaderEdit {
        let range: Range<Int>
        let oldText: String
        let newText: String
        let description: String
    }

    /// The edits that bring `declaration`'s header to what `request` asks for; empty when it already has it.
    static func headerEdits(for declaration: Declaration, request: Request, isInterfaceMember: Bool) -> [HeaderEdit] {
        let node = declaration.node
        let bytes = declaration.bytes
        func slice(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        var edits: [HeaderEdit] = []

        var typeEdit: HeaderEdit?
        if let wanted = request.returnType?.trimmingCharacters(in: .whitespacesAndNewlines), node.type == "method_declaration",
           let typeNode = node.child(byFieldName: "type"), !sameType(wanted, typeNode.text) {
            typeEdit = HeaderEdit(range: typeNode.byteRange, oldText: typeNode.text, newText: wanted, description: "change return type")
        }

        var insertion: HeaderEdit?
        if let target = request.visibility, !isInterfaceMember, currentVisibility(of: node) != target {
            let modifiers = node.firstNamedChild(ofType: "modifiers")
            let token = modifiers?.children.first { ["public", "protected", "private"].contains($0.type) }
            if let token {
                if let keyword = target.keyword {
                    edits.append(HeaderEdit(range: token.byteRange, oldText: token.text, newText: keyword, description: "change access"))
                } else {
                    var end = token.endByte
                    while end < bytes.count, bytes[end] == 0x20 || bytes[end] == 0x09 { end += 1 }
                    edits.append(HeaderEdit(range: token.startByte..<end, oldText: slice(token.startByte..<end), newText: "", description: "change access"))
                }
            } else if let keyword = target.keyword {
                if let modifiers {
                    if let first = modifiers.children.first(where: { $0.type != "marker_annotation" && $0.type != "annotation" }) {
                        insertion = HeaderEdit(range: first.startByte..<first.startByte, oldText: "", newText: "\(keyword) ", description: "change access")
                    } else {
                        insertion = HeaderEdit(range: modifiers.endByte..<modifiers.endByte, oldText: "", newText: " \(keyword)", description: "change access")
                    }
                } else if let anchor = node.child(byFieldName: "type_parameters")?.startByte
                            ?? node.child(byFieldName: "type")?.startByte ?? node.child(byFieldName: "name")?.startByte {
                    insertion = HeaderEdit(range: anchor..<anchor, oldText: "", newText: "\(keyword) ", description: "change access")
                }
            }
        }
        // The access keyword and the return type can start at the same byte: one edit, not two that overlap.
        if let insertion, let typeEdit, insertion.range.lowerBound == typeEdit.range.lowerBound {
            edits.append(HeaderEdit(
                range: typeEdit.range, oldText: typeEdit.oldText, newText: insertion.newText + typeEdit.newText,
                description: "change access and return type"))
        } else {
            if let insertion { edits.append(insertion) }
            if let typeEdit { edits.append(typeEdit) }
        }

        if let wanted = request.thrownTypes {
            let clause = node.firstNamedChild(ofType: "throws")
            let current = thrownNames(of: node)
            if wanted.map({ $0.filter { !$0.isWhitespace } }) != current.map({ $0.filter { !$0.isWhitespace } }) {
                if wanted.isEmpty {
                    if let clause {
                        var start = clause.startByte
                        while start > 0, bytes[start - 1] == 0x20 || bytes[start - 1] == 0x09 { start -= 1 }
                        edits.append(HeaderEdit(range: start..<clause.endByte, oldText: slice(start..<clause.endByte), newText: "", description: "remove throws"))
                    }
                } else {
                    let text = "throws " + wanted.joined(separator: ", ")
                    if let clause {
                        edits.append(HeaderEdit(range: clause.byteRange, oldText: clause.text, newText: text, description: "change throws"))
                    } else {
                        let at = node.child(byFieldName: "dimensions")?.endByte ?? declaration.list.endByte
                        edits.append(HeaderEdit(range: at..<at, oldText: "", newText: " " + text, description: "add throws"))
                    }
                }
            }
        }
        return edits
    }

    /// A (possibly qualified) class name: identifiers separated by dots.
    static func isPlausibleTypeName(_ name: String) -> Bool {
        let parts = name.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { part in
            guard let first = part.first, first.isLetter || first == "_" || first == "$" else { return false }
            return part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
        }
    }

    /// The access level a method or constructor declaration has now.
    static func currentVisibility(of node: SyntaxNode) -> JavaSignatureVisibility {
        let tokens = node.firstNamedChild(ofType: "modifiers")?.children.map(\.type) ?? []
        if tokens.contains("public") { return .public }
        if tokens.contains("protected") { return .protected }
        if tokens.contains("private") { return .private }
        return .packagePrivate
    }

    /// The exception types of the declaration's `throws` clause, as written.
    static func thrownNames(of node: SyntaxNode) -> [String] {
        guard let clause = node.firstNamedChild(ofType: "throws") else { return [] }
        return clause.namedChildren.filter { $0.type != "line_comment" && $0.type != "block_comment" }.map(\.text)
    }

    private static let uncheckedNames: Set<String> = [
        "RuntimeException", "Error", "IllegalArgumentException", "IllegalStateException", "UncheckedIOException",
        "NullPointerException", "UnsupportedOperationException", "IndexOutOfBoundsException", "ClassCastException",
    ]

    /// Whether callers have to handle `name`: false for a `RuntimeException` or an `Error`, true when it is a checked
    /// exception or cannot be resolved (the warning prefers a false alarm to silence).
    static func isChecked(_ name: String, index: JavaIndex) async -> Bool {
        let simple = String(name.split(separator: ".").last ?? Substring(name))
        if uncheckedNames.contains(simple) { return false }
        guard let stub = await index.classes(simpleName: simple, limit: 8).first(where: { $0.kind == .classKind }) else { return true }
        let closure = await JavaMemberLookup.supertypeClosure(of: stub.qualifiedName, index: index)
        return !closure.contains("java.lang.RuntimeException") && !closure.contains("java.lang.Error")
    }

    /// Whether the code around `node` already deals with `exception`: a `catch` of it (or of `Exception` /
    /// `Throwable`) around the node, or a `throws` clause on the enclosing method that names it or those. The
    /// exception hierarchy is not consulted, so a `catch (IOException)` does not count for a subclass: this errs
    /// towards warning.
    static func handles(_ exception: String, at node: SyntaxNode) -> Bool {
        func last(_ name: String) -> String { String(name.split(separator: ".").last ?? Substring(name)) }
        let accepted: Set<String> = [last(exception), "Exception", "Throwable"]
        var child = node
        var current = node.parent
        while let ancestor = current {
            switch ancestor.type {
            case "try_statement", "try_with_resources_statement":
                if let body = ancestor.child(byFieldName: "body"), body.byteRange.contains(child.startByte) {
                    for clause in ancestor.namedChildren(ofType: "catch_clause") {
                        var stack = [clause]
                        while let next = stack.popLast() {
                            if next.type == "type_identifier", accepted.contains(last(next.text)) { return true }
                            if next.type != "block" { stack.append(contentsOf: next.namedChildren) }
                        }
                    }
                }
            case "method_declaration", "constructor_declaration":
                return thrownNames(of: ancestor).contains { accepted.contains(last($0)) }
            case "lambda_expression", "class_body":
                return false
            default:
                break
            }
            child = ancestor
            current = ancestor.parent
        }
        return false
    }

    // MARK: - Delegate

    /// The old method kept as a forwarder to the new one: `int run(int a) { return run(a, 0); }`, a `default`
    /// method when it is an interface's. Existing callers keep calling it, so none of them is rewritten.
    static func delegateText(
        for declaration: Declaration, oldName: String, newName: String, newParameters: [JavaSignatureParameter],
        request: Request, isInterfaceMember: Bool
    ) -> String {
        let node = declaration.node
        let bytes = declaration.bytes
        // The indent of the line the declaration starts on.
        var lineStart = node.startByte
        while lineStart > 0, bytes[lineStart - 1] != 0x0A { lineStart -= 1 }
        var indentEnd = lineStart
        while indentEnd < node.startByte, bytes[indentEnd] == 0x20 || bytes[indentEnd] == 0x09 { indentEnd += 1 }
        let indent = String(decoding: bytes[lineStart..<indentEnd], as: UTF8.self)

        let modifiers = node.firstNamedChild(ofType: "modifiers")?.children.map(\.type) ?? []
        let isStatic = modifiers.contains("static")
        var header = ""
        if isInterfaceMember {
            if !isStatic { header += "default " } else { header += "static " }
        } else {
            if let keyword = currentVisibility(of: node).keyword { header += keyword + " " }
            if isStatic { header += "static " }
        }
        if let typeParameters = node.child(byFieldName: "type_parameters") { header += typeParameters.text + " " }
        let returnType = node.child(byFieldName: "type")?.text ?? "void"
        header += "\(returnType) \(oldName)\(declaration.list.text)"
        let thrown = request.thrownTypes ?? thrownNames(of: node)
        if !thrown.isEmpty { header += " throws " + thrown.joined(separator: ", ") }

        let oldParameters = JavaSyntaxLists.parameters(declaration.list)
        let oldNames = oldParameters.map { parameter in
            parameter.child(byFieldName: "name")?.text
                ?? parameter.firstNamedChild(ofType: "variable_declarator")?.child(byFieldName: "name")?.text ?? ""
        }
        var arguments: [String] = []
        for parameter in newParameters {
            if let old = parameter.oldIndex, old < oldNames.count {
                arguments.append(oldNames[old])
            } else {
                let value = parameter.callSiteValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { arguments.append(value) }
            }
        }
        let call = "\(newName)(\(arguments.joined(separator: ", ")));"
        let statement = returnType == "void" ? call : "return \(call)"
        return "\(header) {\n\(indent)    \(statement)\n\(indent)}"
    }

    /// The members of `members` that no other member is a supertype of: where a delegate goes. An interface and a
    /// class that implements it give one root (the interface), so the delegate is inherited by every implementation.
    static func familyRoots(_ members: [JavaMethodFamilyMember], index: JavaIndex) async -> Set<String> {
        var roots = Set<String>()
        for member in members {
            let closure = await JavaMemberLookup.supertypeClosure(of: member.declaringClass, index: index)
            let hasSuper = members.contains { other in
                other.declaringClass != member.declaringClass && closure.contains(other.declaringClass)
            }
            if !hasSuper { roots.insert(member.declaringClass) }
        }
        return roots
    }

    // MARK: - Method references

    /// A lambda equivalent to `reference` that calls the changed method. The functional interface the reference was
    /// given still has the old shape, so the lambda keeps the *old* arity (one more for an unbound receiver,
    /// `Type::instanceMethod`) and passes what the new list asks for.
    ///
    /// Only receivers that mean the same thing when evaluated on every call are converted: `this`, `super`, a type
    /// name. `expr::m` evaluates `expr` **once**, when the reference is made; a lambda would read a variable or field
    /// again on each call, which behaves differently if it is reassigned or was null (and a lambda cannot capture a
    /// local that is not effectively final at all). Those return `nil` and stay a warning.
    static func lambdaForReference(
        _ reference: SyntaxNode, oldArity: Int, isStatic: Bool, newName: String,
        newParameters: [JavaSignatureParameter], source: String
    ) -> String? {
        let parts = reference.namedChildren.filter { $0.type != "line_comment" && $0.type != "block_comment" }
        guard parts.count == 2, parts[1].type == "identifier", let receiver = parts.first else { return nil }
        let receiverText = receiver.text
        let isUnbound: Bool
        switch receiver.type {
        case "this", "super":
            isUnbound = false
        case "identifier", "type_identifier", "scoped_type_identifier", "scoped_identifier":
            guard receiverText.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" || $0 == "." }) else { return nil }
            if isStatic {
                // `Type::staticMethod`: the receiver is a type.
                isUnbound = false
            } else {
                // An instance method named through a name: a type (`Type::m`, the receiver becomes the first
                // argument) only when the name looks like one. A lowercase name is a variable, and an all-capitals
                // name is most likely a constant (`INSTANCE::run`): neither is converted.
                let simple = receiverText.split(separator: ".").last.map(String.init) ?? receiverText
                guard let first = simple.first, first.isUppercase else { return nil }
                let looksLikeConstant = simple.count > 1 && simple.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
                guard !looksLikeConstant else { return nil }
                isUnbound = true
            }
        default:
            // A field access, a call, `new`, anything else: evaluated once by the reference.
            return nil
        }
        let count = oldArity + (isUnbound ? 1 : 0)
        var names: [String] = []
        var counter = 0
        while names.count < count {
            let candidate = "arg\(counter)"
            counter += 1
            if !source.contains(candidate) { names.append(candidate) }
        }
        let offset = isUnbound ? 1 : 0
        var arguments: [String] = []
        for parameter in newParameters {
            if let old = parameter.oldIndex, old + offset < names.count {
                arguments.append(names[old + offset])
            } else {
                let value = parameter.callSiteValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { arguments.append(value) }
            }
        }
        let target = isUnbound ? names[0] : receiverText
        return "(\(names.joined(separator: ", "))) -> \(target).\(newName)(\(arguments.joined(separator: ", ")))"
    }
}
