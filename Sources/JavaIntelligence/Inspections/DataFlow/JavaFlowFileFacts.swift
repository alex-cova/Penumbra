import Foundation

/// What the flow analysis may know about a file beyond one method's locals: which identifiers name a field of
/// an enclosing class, and what a method of the same file returns. Both come from the file's own declarations
/// and nothing else, so each answer is `nil` the moment an inherited member, an overload or an override could
/// change it.
final class JavaFlowFileFacts: @unchecked Sendable {
    private let lock = NSLock()
    private var returnCache: [Int: JavaNullness?] = [:]
    private var hasNonNullParameters: Bool?
    private var allFieldKeys: Set<Int>?
    private var annotatedFields: [Int: JavaNullness]?
    private var effectCache: [Int: JavaMethodEffect?] = [:]
    private var effectsInProgress = Set<Int>()
    private var contractCache: [Int: JavaContract?] = [:]
    private var storedPackageDefault: JavaNullnessDefault?

    /// The default a `package-info` sets for this file's package (`@NullMarked` and kin); set once when the pass starts.
    var packageDefault: JavaNullnessDefault? {
        get { lock.lock(); defer { lock.unlock() }; return storedPackageDefault }
        set { lock.lock(); storedPackageDefault = newValue; hasNonNullParameters = nil; lock.unlock() }
    }

    private static let bodyTypes: Set<String> = ["class_body", "enum_body", "interface_body"]

    // MARK: Fields

    /// Every field declarator's name start in the file (static or not): the state keys that a call may change.
    func fieldKeys(root: SyntaxNode) -> Set<Int> {
        lock.lock()
        if let allFieldKeys { lock.unlock(); return allFieldKeys }
        lock.unlock()
        var keys = Set<Int>()
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == "field_declaration" {
                for declarator in node.namedChildren(ofType: "variable_declarator") {
                    if let name = declarator.child(byFieldName: "name") { keys.insert(name.startByte) }
                }
            }
            stack.append(contentsOf: node.namedChildren)
        }
        lock.lock()
        allFieldKeys = keys
        lock.unlock()
        return keys
    }

    /// The nullness each annotated field promises (`@Nullable`, `@NonNull` and their kin), by declarator name start.
    func annotatedFieldNullness(root: SyntaxNode) -> [Int: JavaNullness] {
        lock.lock()
        if let annotatedFields { lock.unlock(); return annotatedFields }
        lock.unlock()
        var result: [Int: JavaNullness] = [:]
        var stack = [root]
        while let node = stack.popLast() {
            if node.type == "field_declaration", let promise = JavaNullAnnotations.nullness(of: node) {
                for declarator in node.namedChildren(ofType: "variable_declarator") {
                    if let name = declarator.child(byFieldName: "name") { result[name.startByte] = promise }
                }
            }
            stack.append(contentsOf: node.namedChildren)
        }
        lock.lock()
        annotatedFields = result
        lock.unlock()
        return result
    }

    /// The key of the field `identifier` names when it is read or written as a bare name (not a local, not a
    /// method name, not the part after a dot): the declarator's name start, or nil when the name could also come
    /// from a supertype, a static import or an outer scope this file does not show.
    static func fieldKey(of identifier: SyntaxNode) -> Int? {
        if let parent = identifier.parent {
            switch parent.type {
            case "method_invocation" where parent.child(byFieldName: "name")?.byteRange == identifier.byteRange: return nil
            case "field_access" where parent.child(byFieldName: "field")?.byteRange == identifier.byteRange: return nil
            case "method_reference", "labeled_statement", "break_statement", "continue_statement", "scoped_identifier",
                 "formal_parameter", "spread_parameter", "catch_formal_parameter", "variable_declarator", "annotation",
                 "marker_annotation", "element_value_pair", "lambda_expression", "inferred_parameters":
                return nil
            default: break
            }
        }
        return declaredField(named: identifier.text, from: identifier)
    }

    /// `this.name`: the field of the innermost enclosing class that declares it.
    static func fieldKey(ofThisAccess access: SyntaxNode) -> Int? {
        guard access.type == "field_access", access.child(byFieldName: "object")?.type == "this",
              let name = access.child(byFieldName: "field")?.text else { return nil }
        return declaredField(named: name, from: access, onlyInnermost: true)
    }

    private static func declaredField(named name: String, from node: SyntaxNode, onlyInnermost: Bool = false) -> Int? {
        var current = node.parent
        while let body = current {
            defer { current = body.parent }
            guard bodyTypes.contains(body.type) else { continue }
            if let key = field(named: name, in: body) { return key }
            if onlyInnermost { return nil }
            // A name this class does not declare may come from its supertype, which shadows outer scopes.
            guard let owner = body.parent, hasNoSupertype(owner) else { return nil }
        }
        return nil
    }

    private static func field(named name: String, in body: SyntaxNode) -> Int? {
        var containers = [body]
        containers.append(contentsOf: body.namedChildren(ofType: "enum_body_declarations"))
        for container in containers {
            for member in container.namedChildren where member.type == "field_declaration" || member.type == "constant_declaration" {
                for declarator in member.namedChildren(ofType: "variable_declarator") {
                    guard let declared = declarator.child(byFieldName: "name"), declared.text == name else { continue }
                    // Another thread may write a volatile field between any two reads.
                    let isVolatile = (member.firstNamedChild(ofType: "modifiers")?.children ?? []).contains { $0.type == "volatile" }
                    return isVolatile ? nil : declared.startByte
                }
            }
        }
        return nil
    }

    private static func hasNoSupertype(_ owner: SyntaxNode) -> Bool {
        switch owner.type {
        case "class_declaration":
            return owner.child(byFieldName: "superclass") == nil && owner.child(byFieldName: "interfaces") == nil
        case "enum_declaration", "interface_declaration":
            return owner.child(byFieldName: "interfaces") == nil && owner.firstNamedChild(ofType: "extends_interfaces") == nil
        default:
            // A record's components, an anonymous class's supertype, anything else: not shown here.
            return false
        }
    }

    // MARK: Returns

    /// What a call to a method of this file returns, judged from the method's own `return` statements: `.null` when
    /// every one is `null`, `.nullable` when some are and others are not provably non-null, `.nonNull` when every
    /// one is a literal, a `new` or `this`. Only a call that can reach exactly one method qualifies: unqualified
    /// or `this.`, that name and arity once in the innermost class that declares it, and the method cannot be
    /// overridden (`private`, `static`, `final`, or in a `final` class).
    func nullness(ofCall call: SyntaxNode) -> JavaNullness? {
        guard call.type == "method_invocation", let name = call.child(byFieldName: "name")?.text else { return nil }
        if let object = call.child(byFieldName: "object"), object.type != "this" { return nil }
        let arity = JavaSyntaxLists.count(call.child(byFieldName: "arguments"))
        // An annotation is the author's promise and holds for an overriding method too, so it needs no proof that the
        // method cannot be overridden, only that the call reaches exactly this declaration.
        if let promised = Self.uniqueMethod(named: name, arity: arity, from: call).flatMap({ JavaNullAnnotations.nullness(of: $0) }) {
            return promised
        }
        guard let method = Self.declaredMethod(named: name, arity: arity, from: call) else { return nil }
        lock.lock()
        if let cached = returnCache[method.startByte] { lock.unlock(); return cached }
        lock.unlock()
        let result = Self.summary(of: method)
        lock.lock()
        returnCache[method.startByte] = .some(result)
        lock.unlock()
        return result
    }

    /// The `@Contract` of the method of this file an unqualified or `this.` call reaches, like an annotation on its result: the
    /// author's promise, so the call only has to reach exactly this declaration.
    func contract(ofCall call: SyntaxNode) -> JavaContract? {
        guard JavaFlowContracts.enabled, call.type == "method_invocation", let name = call.child(byFieldName: "name")?.text else { return nil }
        if let object = call.child(byFieldName: "object"), object.type != "this" { return nil }
        let arity = JavaSyntaxLists.count(call.child(byFieldName: "arguments"))
        guard let method = Self.uniqueMethod(named: name, arity: arity, from: call) else { return nil }
        lock.lock()
        if let cached = contractCache[method.startByte] { lock.unlock(); return cached }
        lock.unlock()
        let parsed = JavaContract.of(method: method)
        lock.lock()
        contractCache[method.startByte] = .some(parsed)
        lock.unlock()
        return parsed
    }

    /// The parameters that the method of this file a call reaches promises `@NonNull`, by argument index with the parameter's
    /// name. Like a result annotation, it is the author's promise and holds whether or not the method can be overridden, so
    /// the call only has to reach exactly this declaration: unqualified or `this.`, that name and arity once in the
    /// innermost class that declares it.
    func nonNullParameters(ofCall call: SyntaxNode) -> [Int: String]? {
        guard JavaFlowContracts.enabled, declaresNonNullParameters(in: call), call.type == "method_invocation", let name = call.child(byFieldName: "name")?.text else { return nil }
        if let object = call.child(byFieldName: "object"), object.type != "this" { return nil }
        let arity = JavaSyntaxLists.count(call.child(byFieldName: "arguments"))
        return Self.uniqueMethod(named: name, arity: arity, from: call).flatMap { nonNullParameters(of: $0) }
    }

    /// Whether the call can only reach a method this file declares (so the stored cross-file answer is not wanted).
    func reachesMethodOfThisFile(_ call: SyntaxNode) -> Bool {
        guard call.type == "method_invocation", let name = call.child(byFieldName: "name")?.text else { return false }
        if let object = call.child(byFieldName: "object"), object.type != "this" { return false }
        return Self.uniqueMethod(named: name, arity: JavaSyntaxLists.count(call.child(byFieldName: "arguments")), from: call) != nil
    }

    /// The `@NonNull` parameters of the constructor a `new T(...)` reaches when this file declares `T` once and it has one
    /// constructor of that arity.
    func nonNullParameters(ofCreation creation: SyntaxNode) -> [Int: String]? {
        guard JavaFlowContracts.enabled, declaresNonNullParameters(in: creation), creation.type == "object_creation_expression", !creation.isQualifiedCreation,
              let typeNode = creation.child(byFieldName: "type") else { return nil }
        let named = typeNode.type == "generic_type" ? (typeNode.namedChild(at: 0) ?? typeNode) : typeNode
        guard named.type == "type_identifier" else { return nil }
        let arity = JavaSyntaxLists.count(creation.child(byFieldName: "arguments"))
        var classes: [SyntaxNode] = []
        var top = creation
        while let parent = top.parent { top = parent }
        var stack = [top]
        while let node = stack.popLast() {
            if node.type == "class_declaration" || node.type == "enum_declaration", node.child(byFieldName: "name")?.text == named.text {
                classes.append(node)
            }
            stack.append(contentsOf: node.namedChildren)
        }
        guard classes.count == 1, let body = classes[0].child(byFieldName: "body") else { return nil }
        let constructors = body.namedChildren(ofType: "constructor_declaration").filter { JavaSyntaxLists.parameterCount(of: $0) == arity }
        guard constructors.count == 1 else { return nil }
        return nonNullParameters(of: constructors[0])
    }

    /// Whether any parameter in this file carries a `@NonNull`-style annotation, found once per tree. Most files have none,
    /// and then no call needs its callee looked up to answer.
    private func declaresNonNullParameters(in node: SyntaxNode) -> Bool {
        lock.lock()
        if let known = hasNonNullParameters { lock.unlock(); return known }
        lock.unlock()
        var top = node
        while let parent = top.parent { top = parent }
        var found = false
        var stack = [top]
        while let current = stack.popLast(), !found {
            if current.type == "formal_parameter", JavaNullAnnotations.parameterNullness(of: current, packageDefault: packageDefault) == .nonNull { found = true }
            stack.append(contentsOf: current.namedChildren)
        }
        lock.lock()
        hasNonNullParameters = found
        lock.unlock()
        return found
    }

    private func nonNullParameters(of declaration: SyntaxNode) -> [Int: String]? {
        guard let parameters = declaration.child(byFieldName: "parameters") else { return nil }
        var result: [Int: String] = [:]
        var index = 0
        for parameter in parameters.namedChildren where parameter.type == "formal_parameter" || parameter.type == "spread_parameter" {
            defer { index += 1 }
            guard parameter.type == "formal_parameter", JavaNullAnnotations.parameterNullness(of: parameter, packageDefault: packageDefault) == .nonNull,
                  let name = parameter.child(byFieldName: "name")?.text,
                  let type = parameter.child(byFieldName: "type")?.type,
                  !["integral_type", "floating_point_type", "boolean_type"].contains(type) else { continue }
            result[index] = name
        }
        return result.isEmpty ? nil : result
    }

    /// The method of this file an unqualified or `this.` call reaches when it cannot reach any other: that name and arity
    /// once in the innermost declaring class, with a body, and not overridable.
    func calleeDeclaration(of call: SyntaxNode) -> SyntaxNode? {
        guard call.type == "method_invocation", let name = call.child(byFieldName: "name")?.text else { return nil }
        if let object = call.child(byFieldName: "object"), object.type != "this" { return nil }
        return Self.declaredMethod(named: name, arity: JavaSyntaxLists.count(call.child(byFieldName: "arguments")), from: call)
    }

    /// The effect of `method`, computed once. A method that is being computed (it calls itself, directly or not) has
    /// none: the answer would depend on itself.
    func effect(ofMethod method: SyntaxNode, compute: () -> JavaMethodEffect?) -> JavaMethodEffect? {
        let key = method.startByte
        lock.lock()
        if let cached = effectCache[key] { lock.unlock(); return cached }
        if effectsInProgress.contains(key) { lock.unlock(); return nil }
        effectsInProgress.insert(key)
        lock.unlock()
        let result = compute()
        lock.lock()
        effectsInProgress.remove(key)
        effectCache[key] = .some(result)
        lock.unlock()
        return result
    }

    /// The one method `name` with `arity` that the innermost class declaring it has, overridable or not.
    private static func uniqueMethod(named name: String, arity: Int, from call: SyntaxNode) -> SyntaxNode? {
        var current = call.parent
        while let body = current {
            defer { current = body.parent }
            guard bodyTypes.contains(body.type) else { continue }
            let candidates = ([body] + body.namedChildren(ofType: "enum_body_declarations")).flatMap { container in
                container.namedChildren(ofType: "method_declaration").filter {
                    $0.child(byFieldName: "name")?.text == name && JavaSyntaxLists.parameterCount(of: $0) == arity
                }
            }
            if candidates.count > 1 { return nil }
            if let method = candidates.first { return method }
            guard let owner = body.parent, hasNoSupertype(owner) else { return nil }
        }
        return nil
    }

    private static func declaredMethod(named name: String, arity: Int, from call: SyntaxNode) -> SyntaxNode? {
        var current = call.parent
        while let body = current {
            defer { current = body.parent }
            guard bodyTypes.contains(body.type) else { continue }
            let owner = body.parent
            let candidates = ([body] + body.namedChildren(ofType: "enum_body_declarations")).flatMap { container in
                container.namedChildren(ofType: "method_declaration").filter {
                    $0.child(byFieldName: "name")?.text == name && JavaSyntaxLists.parameterCount(of: $0) == arity
                }
            }
            if candidates.count > 1 { return nil }
            if let method = candidates.first {
                guard method.child(byFieldName: "body") != nil, cannotBeOverridden(method, in: owner) else { return nil }
                return method
            }
            // Not declared here: a supertype could declare it, which would shadow the outer class's.
            guard let owner, hasNoSupertype(owner) else { return nil }
        }
        return nil
    }

    static func cannotBeOverridden(_ method: SyntaxNode, in owner: SyntaxNode?) -> Bool {
        let own = Set((method.firstNamedChild(ofType: "modifiers")?.children ?? []).map(\.type))
        if own.contains("private") || own.contains("static") || own.contains("final") { return true }
        guard let owner, owner.type == "class_declaration" || owner.type == "record_declaration" else { return false }
        if owner.type == "record_declaration" { return true }
        return (owner.firstNamedChild(ofType: "modifiers")?.children ?? []).contains { $0.type == "final" }
    }

    // MARK: Inference for the index

    /// What `method`'s own `return` statements show about its result, when they show a null on some path: `.nullable` for a
    /// method no subclass can replace (static, final, or in a final class or record; not private, since nothing outside the
    /// file calls that), `.nullableIfNotOverridden` for a package-private instance method, which only a class of its package
    /// can override. The index records it as the method's result nullness, so a call from another file can be judged
    /// without the body (a caller checks the second kind against the package's classes first).
    ///
    /// The same syntactic reading as `summary(of:)`, with the null-in, null-out idiom left out: `if (p == null) return null;`,
    /// `p == null ? null : …`, and a trailing `return null;` after `if (p != null) { … return …; }` say "no answer without
    /// an input", which a caller that passes one never sees. A method that carries a nullness annotation keeps it.
    static func inferredResultNullness(of method: SyntaxNode) -> JavaDeclaredNullness? {
        guard JavaFlowContracts.inferenceEnabled, method.type == "method_declaration", let type = method.child(byFieldName: "type"),
              !["void_type", "integral_type", "floating_point_type", "boolean_type"].contains(type.type),
              let body = method.child(byFieldName: "body") else { return nil }
        let modifiers = Set((method.firstNamedChild(ofType: "modifiers")?.children ?? []).map(\.type))
        let owner = owningType(of: method)
        guard !modifiers.contains("private"), !modifiers.contains("abstract"), !modifiers.contains("native"),
              JavaNullAnnotations.nullness(of: method) == nil else { return nil }
        // Nothing can override it, or only a class of its own package can: a package-private instance method of a class is
        // not inherited outside the package, so the index can list every possible overrider.
        let certain = cannotBeOverridden(method, in: owner)
        let confined = !certain && owner?.type == "class_declaration" && !modifiers.contains("public") && !modifiers.contains("protected")
        guard certain || confined else { return nil }
        let parameters = parameterNames(of: method)
        var stack = [body]
        while let node = stack.popLast() {
            switch node.type {
            case "lambda_expression", "class_body", "class_declaration", "record_declaration", "interface_declaration", "enum_declaration":
                continue
            case "return_statement":
                guard let value = node.namedChildren.first(where: { !$0.isComment }) else { continue }
                let answer = valueNullness(of: value, parameters: parameters)
                if (answer == .null || answer == .nullable), !isNullInNullOut(node, in: body, parameters: parameters) {
                    return certain ? .nullable : .nullableIfNotOverridden
                }
                continue
            default:
                stack.append(contentsOf: node.namedChildren)
            }
        }
        return nil
    }

    private static func owningType(of method: SyntaxNode) -> SyntaxNode? {
        var current = method.parent
        while let node = current {
            if ["class_declaration", "record_declaration", "enum_declaration", "interface_declaration", "annotation_type_declaration"].contains(node.type) {
                return node
            }
            current = node.parent
        }
        return nil
    }

    private static func parameterNames(of method: SyntaxNode) -> Set<String> {
        var names = Set<String>()
        for parameter in method.child(byFieldName: "parameters")?.namedChildren ?? [] {
            if let name = parameter.child(byFieldName: "name")?.text { names.insert(name) }
            else if let name = parameter.firstNamedChild(ofType: "variable_declarator")?.child(byFieldName: "name")?.text { names.insert(name) }
        }
        return names
    }

    /// The nullness of a returned expression, where `p == null ? null : x` counts as `x` (null in, null out).
    private static func valueNullness(of expression: SyntaxNode, parameters: Set<String>) -> JavaNullness {
        guard JavaStackSpace.hasRoom() else {
            return .unknown
        }
        let node = expression.unparenthesized
        guard node.type == "ternary_expression", let condition = node.child(byFieldName: "condition"),
              let yes = node.child(byFieldName: "consequence"), let no = node.child(byFieldName: "alternative") else {
            return nullness(of: node)
        }
        let text = normalized(condition.text)
        if parameters.contains(where: { tests($0, in: text, equalsNull: true) }) { return valueNullness(of: no, parameters: parameters) }
        if parameters.contains(where: { tests($0, in: text, equalsNull: false) }) { return valueNullness(of: yes, parameters: parameters) }
        let a = valueNullness(of: yes, parameters: parameters)
        let b = valueNullness(of: no, parameters: parameters)
        if a == .null && b == .null { return .null }
        if a == .null || a == .nullable || b == .null || b == .nullable { return .nullable }
        return a == .nonNull && b == .nonNull ? .nonNull : .unknown
    }

    /// A `return null;` that only happens when an argument was null: in the consequence of `if (p == null)`, in the
    /// alternative of `if (p != null)`, or the method's last statement after an earlier `if (p != null) { … }` at its top level.
    private static func isNullInNullOut(_ statement: SyntaxNode, in body: SyntaxNode, parameters: Set<String>) -> Bool {
        var child = statement
        while let parent = child.parent, child.byteRange != body.byteRange {
            if parent.type == "if_statement", let condition = parent.child(byFieldName: "condition") {
                let text = normalized(condition.text)
                let inConsequence = parent.child(byFieldName: "consequence").map { $0.byteRange.contains(statement.startByte) } ?? false
                let inAlternative = parent.child(byFieldName: "alternative").map { $0.byteRange.contains(statement.startByte) } ?? false
                if inConsequence, parameters.contains(where: { tests($0, in: text, equalsNull: true) }) { return true }
                if inAlternative, parameters.contains(where: { tests($0, in: text, equalsNull: false) }) { return true }
            }
            child = parent
        }
        // `if (p != null) { … return …; }  return null;`
        guard statement.parent?.byteRange == body.byteRange,
              let earlier = body.namedChildren.last(where: { $0.type == "if_statement" && $0.startByte < statement.startByte }),
              let condition = earlier.child(byFieldName: "condition") else { return false }
        let text = normalized(condition.text)
        return parameters.contains { tests($0, in: text, equalsNull: false) }
    }

    /// Whether the condition text (no whitespace) compares `name` with `null` (`==` or `!=`), as a whole identifier.
    private static func tests(_ name: String, in text: String, equalsNull: Bool) -> Bool {
        let op = equalsNull ? "==" : "!="
        for pattern in ["\(name)\(op)null", "null\(op)\(name)"] {
            var search = text.startIndex..<text.endIndex
            while let found = text.range(of: pattern, range: search) {
                let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
                let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
                let boundaryBefore = pattern.hasPrefix(name) ? !(before.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." } ?? false) : true
                let boundaryAfter = pattern.hasSuffix(name) ? !(after.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false) : true
                if boundaryBefore && boundaryAfter { return true }
                search = found.upperBound..<text.endIndex
            }
        }
        return false
    }

    private static func normalized(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    private static func summary(of method: SyntaxNode) -> JavaNullness? {
        // A primitive or void result is never null.
        guard let type = method.child(byFieldName: "type"),
              !["void_type", "integral_type", "floating_point_type", "boolean_type"].contains(type.type),
              let body = method.child(byFieldName: "body") else { return nil }
        var results: [JavaNullness] = []
        var stack = [body]
        while let node = stack.popLast() {
            switch node.type {
            case "lambda_expression", "class_body", "class_declaration", "record_declaration", "interface_declaration", "enum_declaration":
                continue
            case "return_statement":
                if let value = node.namedChildren.first(where: { !$0.isComment }) { results.append(nullness(of: value)) }
                continue
            default:
                stack.append(contentsOf: node.namedChildren)
            }
        }
        guard !results.isEmpty else { return nil }
        if results.allSatisfy({ $0 == .null }) { return JavaNullness.null }
        if results.contains(where: { $0 == .null || $0 == .nullable }) { return JavaNullness.nullable }
        if results.allSatisfy({ $0 == .nonNull }) { return JavaNullness.nonNull }
        return nil
    }

    private static func nullness(of expression: SyntaxNode) -> JavaNullness {
        // Ternaries nest one level per branch, and this runs on whatever thread asks.
        guard JavaStackSpace.hasRoom() else {
            return .unknown
        }
        let node = expression.unparenthesized
        switch node.type {
        case "null_literal":
            return .null
        case "string_literal", "text_block", "character_literal", "decimal_integer_literal", "decimal_floating_point_literal",
             "object_creation_expression", "array_creation_expression", "this", "lambda_expression", "method_reference",
             "true", "false":
            return .nonNull
        case "ternary_expression":
            guard let yes = node.child(byFieldName: "consequence"), let no = node.child(byFieldName: "alternative") else { return .unknown }
            let a = nullness(of: yes)
            let b = nullness(of: no)
            if a == .null && b == .null { return .null }
            if a == .null || a == .nullable || b == .null || b == .nullable { return .nullable }
            return a == .nonNull && b == .nonNull ? .nonNull : .unknown
        default:
            return .unknown
        }
    }
}
