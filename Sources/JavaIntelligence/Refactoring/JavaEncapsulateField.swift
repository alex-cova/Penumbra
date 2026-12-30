import EditorIntelligence
import Foundation

/// Encapsulates a field (private + accessors + external usage rewrites) and generates getters/setters.
/// Encapsulating refuses, with the reason, whatever it can't rewrite without changing what the program does.
enum JavaEncapsulateField {
    struct FieldContext: @unchecked Sendable {
        let symbolID: JavaSymbolID
        let declaringClass: String
        let fieldName: String
        let typeText: String
        let isStatic: Bool
        let isFinal: Bool
        let isPrivate: Bool
        let declaringTypeDecl: SyntaxNode
        let fieldDeclaration: SyntaxNode
        let declarationURL: URL
        let declarationSource: String

        var className: String { String(declaringClass.split(separator: ".").last ?? "") }
    }

    private struct Refusal: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    // MARK: - Availability

    static func fieldContext(
        source: String,
        url: URL,
        caretUTF16: Int,
        index: JavaIndex,
        environment: JavaReferenceEnvironment
    ) async -> FieldContext? {
        guard !source.isEmpty,
              JavaSyntaxParser().parse(source) != nil else { return nil }
        guard let id = await JavaSymbolIdentity.symbolID(
            at: caretUTF16, in: source, url: url, environment: environment
        ), case .field(let declaringClass, let fieldName) = id else { return nil }

        let declarationURL = await declarationFileURL(declaringClass: declaringClass, index: index, preferred: url)
        let declarationSource = await declarationSource(for: declarationURL, preferred: source, preferredURL: url, environment: environment)
        guard let declarationTree = JavaSyntaxParser().parse(declarationSource),
              let located = locateField(declaringClass: declaringClass, name: fieldName, tree: declarationTree) else { return nil }
        guard located.typeKind != .interfaceKind, located.typeKind != .annotationKind, located.typeKind != .recordKind else {
            return nil
        }
        if isEnumConstant(located: located) { return nil }

        return FieldContext(
            symbolID: id,
            declaringClass: declaringClass,
            fieldName: fieldName,
            typeText: located.typeText,
            isStatic: located.isStatic,
            isFinal: located.isFinal,
            isPrivate: located.isPrivate,
            declaringTypeDecl: located.typeDecl,
            fieldDeclaration: located.fieldDeclaration,
            declarationURL: declarationURL,
            declarationSource: declarationSource
        )
    }

    static func canGenerateAccessors(_ field: FieldContext) -> Bool {
        let getter = getterName(fieldName: field.fieldName, typeText: field.typeText)
        let setter = setterName(fieldName: field.fieldName)
        let methods = JavaExtractExpression.methodNames(in: field.declaringTypeDecl)
        if field.isFinal {
            return !methods.contains(getter)
        }
        return !methods.contains(getter) || !methods.contains(setter)
    }

    // MARK: - Plans

    static func encapsulatePlan(
        field: FieldContext,
        roots: [URL],
        candidates: any JavaUsageCandidateSource,
        environment: JavaReferenceEnvironment
    ) async -> WorkspaceEditPlan {
        let title = "Encapsulate Field"
        do {
            if field.fieldDeclaration.namedChildren(ofType: "variable_declarator").count > 1 {
                throw Refusal("Declare '\(field.fieldName)' on its own line first: it shares its declaration with other fields.")
            }
            let accessors = try existingAccessors(field)
            try await checkInheritance(field, accessors: accessors, index: environment.index)

            var entries: [WorkspaceEditPlanEntry] = []
            var warnings: [String] = []
            let generated = accessorText(field, needsGetter: !accessors.hasGetter, needsSetter: !field.isFinal && !accessors.hasSetter)
            if !generated.isEmpty {
                entries.append(accessorEntry(field, text: generated))
            }
            entries += try await rewrittenUsages(
                field: field, roots: roots, candidates: candidates, environment: environment, warnings: &warnings
            )
            if !field.isPrivate, let entry = privatizeEntry(for: field) {
                entries.insert(entry, at: 0)
            }
            guard !entries.isEmpty else {
                return WorkspaceEditPlan(blockingError: "Getter and setter already exist.", title: title)
            }
            return WorkspaceEditPlan(entries: entries, warnings: warnings, title: title)
        } catch let refusal as Refusal {
            return WorkspaceEditPlan(blockingError: refusal.reason, title: title)
        } catch {
            return WorkspaceEditPlan(blockingError: "Could not encapsulate '\(field.fieldName)'.", title: title)
        }
    }

    static func generateAccessorsPlan(field: FieldContext, title: String = "Generate Accessors") async -> WorkspaceEditPlan {
        let getter = getterName(fieldName: field.fieldName, typeText: field.typeText)
        let setter = setterName(fieldName: field.fieldName)
        let methods = JavaExtractExpression.methodNames(in: field.declaringTypeDecl)
        let needsGetter = !methods.contains(getter)
        let needsSetter = !field.isFinal && !methods.contains(setter)
        guard needsGetter || needsSetter else {
            return WorkspaceEditPlan(blockingError: "Getter and setter already exist.", title: title)
        }
        let text = accessorText(field, needsGetter: needsGetter, needsSetter: needsSetter)
        return WorkspaceEditPlan(entries: [accessorEntry(field, text: text)], title: title)
    }

    // MARK: - Naming

    /// JavaBeans: `getFoo` / `isFoo` for booleans, `setFoo` for mutators.
    static func getterName(fieldName: String, typeText: String) -> String {
        let capitalized = capitalize(fieldName)
        return isBooleanType(typeText) ? "is\(capitalized)" : "get\(capitalized)"
    }

    static func setterName(fieldName: String) -> String {
        "set\(capitalize(fieldName))"
    }

    private static func capitalize(_ name: String) -> String {
        guard let first = name.first else { return name }
        return String(first).uppercased() + name.dropFirst()
    }

    private static func isBooleanType(_ typeText: String) -> Bool {
        let trimmed = typeText.trimmingCharacters(in: .whitespaces)
        return trimmed == "boolean" || trimmed == "Boolean"
    }

    // MARK: - Field location

    private struct LocatedField {
        let typeDecl: SyntaxNode
        let fieldDeclaration: SyntaxNode
        let declarator: SyntaxNode
        let typeText: String
        let typeKind: JavaTypeKind
        let isStatic: Bool
        let isFinal: Bool
        let isPrivate: Bool
    }

    private static let typeDeclarationTypes: Set<String> = [
        "class_declaration", "interface_declaration", "enum_declaration",
        "record_declaration", "annotation_type_declaration"
    ]

    private static func locateField(declaringClass: String, name: String, tree: JavaSyntaxTree) -> LocatedField? {
        let packageName = tree.rootNode.namedChildren.first { $0.type == "package_declaration" }
            .flatMap { JavaTypeNodeConverter.dottedName($0.namedChildren.first!) } ?? ""
        var stack: [(node: SyntaxNode, qualifiedName: String)] = []
        for node in tree.rootNode.namedChildren where typeDeclarationTypes.contains(node.type) {
            if let nameNode = node.child(byFieldName: "name") {
                let simple = nameNode.text
                let qualified = packageName.isEmpty ? simple : "\(packageName).\(simple)"
                stack.append((node, qualified))
            }
        }
        while let current = stack.popLast() {
            if current.qualifiedName == declaringClass,
               let located = fieldNamed(name, in: current.node) {
                return located
            }
            guard let body = current.node.child(byFieldName: "body") else { continue }
            for member in body.namedChildren where typeDeclarationTypes.contains(member.type) {
                guard let nameNode = member.child(byFieldName: "name") else { continue }
                stack.append((member, "\(current.qualifiedName).\(nameNode.text)"))
            }
        }
        return nil
    }

    private static func fieldNamed(_ name: String, in typeDecl: SyntaxNode) -> LocatedField? {
        guard let body = typeDecl.child(byFieldName: "body") else { return nil }
        let typeKind = JavaExtractExpression.typeKind(of: typeDecl) ?? .classKind
        for member in body.namedChildren where member.type == "field_declaration" {
            for declarator in member.namedChildren(ofType: "variable_declarator") {
                guard declarator.child(byFieldName: "name")?.text == name else { continue }
                let typeText = member.child(byFieldName: "type")?.text ?? "Object"
                let dimensions = declarator.child(byFieldName: "dimensions")?.text ?? ""
                return LocatedField(
                    typeDecl: typeDecl,
                    fieldDeclaration: member,
                    declarator: declarator,
                    typeText: typeText + dimensions,
                    typeKind: typeKind,
                    isStatic: member.hasModifier("static"),
                    isFinal: member.hasModifier("final"),
                    isPrivate: member.hasModifier("private")
                )
            }
        }
        return nil
    }

    private static func isEnumConstant(located: LocatedField) -> Bool {
        guard located.typeKind == .enumKind else { return false }
        return located.fieldDeclaration.parent?.type == "enum_body_declarations"
            || located.declarator.parent?.parent?.type == "enum_constant"
    }

    // MARK: - Accessor generation

    private enum AccessorKind { case getter, setter }

    private static func accessorText(_ field: FieldContext, needsGetter: Bool, needsSetter: Bool) -> String {
        let indent = JavaExtractExpression.leadingIndent(forNode: field.fieldDeclaration, in: field.declarationSource)
        var text = ""
        if needsGetter { text += accessorMethod(field: field, kind: .getter, indent: indent) }
        if needsSetter { text += accessorMethod(field: field, kind: .setter, indent: indent) }
        return text
    }

    private static func accessorEntry(_ field: FieldContext, text: String) -> WorkspaceEditPlanEntry {
        JavaRefactoringText.planEntry(
            url: field.declarationURL,
            byteRange: field.fieldDeclaration.endByte..<field.fieldDeclaration.endByte,
            oldText: "", newText: "\n" + text,
            source: field.declarationSource, description: "Insert accessors"
        )
    }

    private static func accessorMethod(field: FieldContext, kind: AccessorKind, indent: String) -> String {
        let staticPrefix = field.isStatic ? "static " : ""
        switch kind {
        case .getter:
            let name = getterName(fieldName: field.fieldName, typeText: field.typeText)
            let value = field.isStatic ? field.fieldName : "this.\(field.fieldName)"
            return """
            \(indent)public \(staticPrefix)\(field.typeText) \(name)() {
            \(indent)    return \(value);
            \(indent)}

            """
        case .setter:
            let name = setterName(fieldName: field.fieldName)
            let owner = field.isStatic ? field.className : "this"
            return """
            \(indent)public \(staticPrefix)void \(name)(\(field.typeText) \(field.fieldName)) {
            \(indent)    \(owner).\(field.fieldName) = \(field.fieldName);
            \(indent)}

            """
        }
    }

    // MARK: - Existing and inherited accessors

    private struct Accessors {
        let hasGetter: Bool
        let hasSetter: Bool
    }

    /// The accessors the class already has. They can stand in for the field only when they do nothing but
    /// read or write it; a setter of another type would compete with the new one for the same calls.
    private static func existingAccessors(_ field: FieldContext) throws -> Accessors {
        let getter = getterName(fieldName: field.fieldName, typeText: field.typeText)
        let setter = setterName(fieldName: field.fieldName)
        let methods = field.declaringTypeDecl.child(byFieldName: "body")?.namedChildren
            .flatMap { $0.type == "enum_body_declarations" ? $0.namedChildren : [$0] }
            .filter { $0.type == "method_declaration" } ?? []
        func methodsNamed(_ name: String, arity: Int) -> [SyntaxNode] {
            methods.filter { method in
                method.child(byFieldName: "name")?.text == name && parameters(of: method).count == arity
            }
        }
        var hasGetter = false
        if let existing = methodsNamed(getter, arity: 0).first {
            guard isTrivialGetter(existing, field: field) else {
                throw Refusal("\(getter)() already does more than return '\(field.fieldName)', so callers can't be moved to it.")
            }
            hasGetter = true
        }
        var hasSetter = false
        if !field.isFinal {
            let setters = methodsNamed(setter, arity: 1)
            if let exact = setters.first(where: { parameterType(parameters(of: $0)[0]) == field.typeText }) {
                guard isTrivialSetter(exact, field: field) else {
                    throw Refusal("\(setter)() already does more than assign '\(field.fieldName)', so callers can't be moved to it.")
                }
                hasSetter = true
            } else if !setters.isEmpty {
                throw Refusal("A \(setter)() taking another type already exists; adding a second one could change which is called.")
            }
        }
        return Accessors(hasGetter: hasGetter, hasSetter: hasSetter)
    }

    private static func parameters(of method: SyntaxNode) -> [SyntaxNode] {
        method.child(byFieldName: "parameters")?.namedChildren.filter { $0.type == "formal_parameter" } ?? []
    }

    private static func parameterType(_ parameter: SyntaxNode) -> String {
        (parameter.child(byFieldName: "type")?.text ?? "") + (parameter.child(byFieldName: "dimensions")?.text ?? "")
    }

    private static func singleStatements(of method: SyntaxNode) -> [SyntaxNode] {
        method.child(byFieldName: "body")?.namedChildren.filter { !$0.isComment } ?? []
    }

    private static func isFieldItself(_ node: SyntaxNode, field: FieldContext, shadowedBy parameter: String?) -> Bool {
        let text = node.text.filter { !$0.isWhitespace }
        let qualified = field.isStatic ? "\(field.className).\(field.fieldName)" : "this.\(field.fieldName)"
        if text == qualified {
            return true
        }
        return text == field.fieldName && parameter != field.fieldName
    }

    private static func isTrivialGetter(_ method: SyntaxNode, field: FieldContext) -> Bool {
        guard method.child(byFieldName: "type")?.text == field.typeText else {
            return false
        }
        let statements = singleStatements(of: method)
        guard statements.count == 1, statements[0].type == "return_statement",
              let value = statements[0].namedChildren.first(where: { !$0.isComment }) else { return false }
        return isFieldItself(value, field: field, shadowedBy: nil)
    }

    private static func isTrivialSetter(_ method: SyntaxNode, field: FieldContext) -> Bool {
        let statements = singleStatements(of: method)
        let returnsThis = statements.count == 2 && statements[1].type == "return_statement"
            && statements[1].namedChildren.first?.type == "this"
        guard statements.count == 1 || returnsThis, statements[0].type == "expression_statement",
              let assignment = statements[0].namedChildren.first, assignment.type == "assignment_expression",
              assignment.operatorText == "=",
              let left = assignment.child(byFieldName: "left"), let right = assignment.child(byFieldName: "right"),
              let name = parameters(of: method).first?.child(byFieldName: "name")?.text else { return false }
        return right.text == name && isFieldItself(left, field: field, shadowedBy: name)
    }

    /// New accessors must not override, or be overridden by, a method that already exists: calls would then
    /// run different code than the field access did.
    private static func checkInheritance(_ field: FieldContext, accessors: Accessors, index: JavaIndex) async throws {
        let getter = getterName(fieldName: field.fieldName, typeText: field.typeText)
        let setter = setterName(fieldName: field.fieldName)
        func clash(in stub: JavaClassStub) -> String? {
            stub.methods.first { method in
                !method.isConstructor && ((method.name == getter && method.parameters.isEmpty)
                    || (!field.isFinal && method.name == setter && method.parameters.count == 1))
            }?.name
        }
        if !accessors.hasGetter || (!field.isFinal && !accessors.hasSetter) {
            let supertypes = await JavaMemberLookup.supertypeClosure(of: field.declaringClass, index: index)
            for name in supertypes.sorted() where name != field.declaringClass {
                guard let stub = await index.classStub(qualifiedName: name), let method = clash(in: stub) else { continue }
                if (method == getter && !accessors.hasGetter) || (method == setter && !accessors.hasSetter) {
                    throw Refusal("\(method)() would override \(stub.simpleName).\(method)().")
                }
            }
        }
        for stub in await index.projectSubtypes(of: field.declaringClass) {
            if let method = clash(in: stub) {
                throw Refusal("\(stub.simpleName) overrides \(method)(), so calls would not reach '\(field.fieldName)'.")
            }
        }
    }

    // MARK: - Privatize

    private static func privatizeEntry(for field: FieldContext) -> WorkspaceEditPlanEntry? {
        let declaration = field.fieldDeclaration
        let keywords = declaration.namedChildren.first { $0.type == "modifiers" }?.children ?? []
        if keywords.contains(where: { $0.type == "private" }) {
            return nil
        }
        if let access = keywords.first(where: { $0.type == "public" || $0.type == "protected" }) {
            return JavaRefactoringText.planEntry(
                url: field.declarationURL, byteRange: access.byteRange, oldText: access.text, newText: "private",
                source: field.declarationSource, description: "Make field private"
            )
        }
        // Package-private: `private` goes before the other modifiers, after any annotations.
        let keyword = keywords.first { !["annotation", "marker_annotation"].contains($0.type) && !$0.isComment }
        guard let anchor = keyword?.startByte ?? declaration.child(byFieldName: "type")?.startByte else {
            return nil
        }
        return JavaRefactoringText.planEntry(
            url: field.declarationURL, byteRange: anchor..<anchor, oldText: "", newText: "private ",
            source: field.declarationSource, description: "Make field private"
        )
    }

    // MARK: - Usage replacement

    private struct ParsedFile {
        let source: String
        let tree: JavaSyntaxTree
    }

    private struct Rewrite {
        let url: URL
        let range: Range<Int>
        let text: String
        let isWrite: Bool
        let isAmbiguous: Bool
    }

    private struct Write {
        let access: SyntaxNode
        let expression: SyntaxNode
        let url: URL
        let isAmbiguous: Bool
    }

    private struct Accesses {
        var files: [URL: ParsedFile] = [:]
        var reads: [Rewrite] = []
        var writes: [Write] = []
    }

    /// Usages outside the class's top-level type become accessor calls: a read replaces only the field's
    /// name, a write replaces the whole assignment (with any reads inside it already rewritten).
    private static func rewrittenUsages(
        field: FieldContext,
        roots: [URL],
        candidates: any JavaUsageCandidateSource,
        environment: JavaReferenceEnvironment,
        warnings: inout [String]
    ) async throws -> [WorkspaceEditPlanEntry] {
        let searchRoots = roots.isEmpty ? [field.declarationURL] : roots
        let usages = await JavaUsageSearch.collect(
            field.symbolID, candidates: candidates, roots: searchRoots, environment: environment, includeDeclarations: false
        )
        var accesses = Accesses()
        for usage in usages where usage.kind != .declaration {
            try await add(usage, to: &accesses, field: field, environment: environment)
        }

        var rewrites: [Rewrite] = []
        for write in accesses.writes {
            guard let file = accesses.files[write.url] else {
                continue
            }
            let inner = accesses.reads.filter { read in
                read.url == write.url && write.expression.startByte <= read.range.lowerBound
                    && read.range.upperBound <= write.expression.endByte
            }
            rewrites.append(try await rewritten(write, field: field, file: file, reads: inner, environment: environment))
            accesses.reads.removeAll { read in inner.contains { $0.url == read.url && $0.range == read.range } }
        }
        rewrites += accesses.reads

        if rewrites.contains(where: \.isAmbiguous) {
            warnings.append("Some usages couldn't be tied to '\(field.fieldName)' for certain. "
                + "They are unchecked and won't compile if they are this field.")
        }
        return planEntries(rewrites, files: accesses.files)
    }

    private static func add(
        _ usage: JavaUsage, to accesses: inout Accesses, field: FieldContext, environment: JavaReferenceEnvironment
    ) async throws {
        let url = usage.url.standardizedFileURL
        let file: ParsedFile
        if let parsed = accesses.files[url] {
            file = parsed
        } else {
            file = try await parsedFile(url, field: field, environment: environment)
            accesses.files[url] = file
        }
        let token = file.tree.node(inByteRange: usage.byteRange)
        guard token.type == "identifier", token.text == field.fieldName else {
            throw Refusal("A usage of '\(field.fieldName)' in \(url.lastPathComponent) can't be rewritten.")
        }
        let outermost = outermostType(of: field.declaringTypeDecl)
        if url == field.declarationURL.standardizedFileURL, outermost.startByte <= token.startByte,
           token.endByte <= outermost.endByte, !isInSubclass(token, of: field) {
            return
        }
        if token.ancestor(ofType: "switch_label") != nil || token.ancestor(ofType: "annotation_argument_list") != nil {
            throw Refusal("'\(field.fieldName)' is used as a constant in \(url.lastPathComponent), where a method call isn't allowed.")
        }
        let ambiguous = usage.confidence == .ambiguous
        let access = fieldAccess(around: token)
        if let expression = assignment(to: access) {
            accesses.writes.append(Write(access: access, expression: expression, url: url, isAmbiguous: ambiguous))
        } else {
            let getter = getterName(fieldName: field.fieldName, typeText: field.typeText)
            accesses.reads.append(Rewrite(url: url, range: token.byteRange, text: "\(getter)()", isWrite: false, isAmbiguous: ambiguous))
        }
    }

    private static func parsedFile(
        _ url: URL, field: FieldContext, environment: JavaReferenceEnvironment
    ) async throws -> ParsedFile {
        let source = await declarationSource(
            for: url, preferred: field.declarationSource, preferredURL: field.declarationURL, environment: environment
        )
        guard let tree = JavaSyntaxParser().parse(source) else {
            throw Refusal("\(url.lastPathComponent), which uses '\(field.fieldName)', can't be read.")
        }
        try checkStaticImport(field, tree: tree, fileName: url.lastPathComponent)
        return ParsedFile(source: source, tree: tree)
    }

    /// `receiver.name` when `token` is its field name, else the bare name.
    private static func fieldAccess(around token: SyntaxNode) -> SyntaxNode {
        guard let parent = token.parent, parent.type == "field_access",
              parent.child(byFieldName: "field")?.byteRange == token.byteRange else {
            return token
        }
        return parent
    }

    /// The assignment or `++`/`--` that writes `access`, looking through parentheses.
    private static func assignment(to access: SyntaxNode) -> SyntaxNode? {
        var target = access
        while let parent = target.parent, parent.type == "parenthesized_expression" {
            target = parent
        }
        guard let parent = target.parent else {
            return nil
        }
        if parent.type == "update_expression" {
            return parent
        }
        let isLeft = parent.child(byFieldName: "left")?.byteRange == target.byteRange
        return parent.type == "assignment_expression" && isLeft ? parent : nil
    }

    /// The setter call that stands in for `write`, with the `reads` inside it already rewritten.
    private static func rewritten(
        _ write: Write, field: FieldContext, file: ParsedFile, reads: [Rewrite], environment: JavaReferenceEnvironment
    ) async throws -> Rewrite {
        let name = write.url.lastPathComponent
        guard isStatementPosition(write.expression) else {
            throw Refusal("The value of an assignment to '\(field.fieldName)' is used in \(name); a setter returns nothing.")
        }
        func text(of node: SyntaxNode) -> String {
            applying(reads, to: node.byteRange, source: file.source)
        }
        let receiver = write.access.type == "field_access" ? write.access.child(byFieldName: "object") : nil
        let prefix = receiver.map { text(of: $0) + "." } ?? ""
        let setter = setterName(fieldName: field.fieldName)
        let value = write.expression.type == "assignment_expression" ? write.expression.child(byFieldName: "right") : nil
        let argument: String
        if write.expression.operatorText == "=", let value {
            argument = text(of: value)
        } else {
            guard isRepeatable(receiver) else {
                throw Refusal("\(name) updates '\(field.fieldName)' through an expression that would be evaluated twice.")
            }
            let getter = getterName(fieldName: field.fieldName, typeText: field.typeText)
            let operation = try operation(of: write.expression)
            let operand = value.map { isPrimary($0) ? text(of: $0) : "(\(text(of: $0)))" } ?? "1"
            let sum = "\(prefix)\(getter)() \(operation) \(operand)"
            let cast = await needsCast(
                field.typeText, operation: operation, value: value, file: file, url: write.url, environment: environment
            )
            argument = cast ? "(\(field.typeText)) (\(sum))" : sum
        }
        return Rewrite(
            url: write.url, range: write.expression.byteRange, text: "\(prefix)\(setter)(\(argument))", isWrite: true,
            isAmbiguous: write.isAmbiguous
        )
    }

    private static func planEntries(_ rewrites: [Rewrite], files: [URL: ParsedFile]) -> [WorkspaceEditPlanEntry] {
        rewrites.sorted { lhs, rhs in
            lhs.url.path != rhs.url.path ? lhs.url.path < rhs.url.path : lhs.range.lowerBound < rhs.range.lowerBound
        }
        .compactMap { rewrite in
            guard let file = files[rewrite.url] else {
                return nil
            }
            return WorkspaceEditPlanEntry(
                url: rewrite.url,
                range: JavaRefactoringText.textRange(for: rewrite.range, in: file.source),
                oldText: file.tree.text(in: rewrite.range),
                newText: rewrite.text,
                lineText: JavaRefactoringText.lineText(forByteRange: rewrite.range, in: file.source),
                description: rewrite.isWrite ? "Replace write" : "Replace read",
                isAmbiguous: rewrite.isAmbiguous
            )
        }
    }

    private static func checkStaticImport(_ field: FieldContext, tree: JavaSyntaxTree, fileName: String) throws {
        let owner = field.declaringClass
        for declaration in tree.rootNode.namedChildren where declaration.type == "import_declaration" {
            let text = declaration.text.filter { !$0.isWhitespace }
            if text == "importstatic\(owner).\(field.fieldName);" || text == "importstatic\(owner).*;" {
                throw Refusal("\(fileName) imports '\(field.fieldName)' statically; a private field can't be imported.")
            }
        }
    }

    private static func outermostType(of declaration: SyntaxNode) -> SyntaxNode {
        var outermost = declaration
        var current = declaration.parent
        while let node = current {
            if typeDeclarationTypes.contains(node.type) { outermost = node }
            current = node.parent
        }
        return outermost
    }

    /// Whether `node` sits in a class of the same file that extends the field's class: a private field isn't
    /// inherited, even inside one outer class.
    private static func isInSubclass(_ node: SyntaxNode, of field: FieldContext) -> Bool {
        var current = node.parent
        while let candidate = current {
            if candidate.byteRange == field.declaringTypeDecl.byteRange {
                return false
            }
            if candidate.type == "class_declaration", let superclass = candidate.child(byFieldName: "superclass"),
               superclass.namedChildren.last?.text.split(separator: ".").last.map(String.init) == field.className {
                return true
            }
            current = candidate.parent
        }
        return false
    }

    private static func isStatementPosition(_ expression: SyntaxNode) -> Bool {
        guard let parent = expression.parent else {
            return false
        }
        if parent.type == "expression_statement" {
            return true
        }
        return parent.type == "for_statement" && parent.child(byFieldName: "condition")?.byteRange != expression.byteRange
    }

    /// Whether evaluating a receiver twice gives the same object with no effect.
    private static func isRepeatable(_ node: SyntaxNode?) -> Bool {
        guard let node else {
            return true
        }
        switch node.type {
        case "identifier", "this", "super", "scoped_identifier":
            return true
        case "field_access":
            return isRepeatable(node.child(byFieldName: "object"))
        case "array_access":
            let index = node.child(byFieldName: "index")
            return isRepeatable(node.child(byFieldName: "array"))
                && (index?.type == "identifier" || index?.type.hasSuffix("_literal") == true)
        case "parenthesized_expression":
            return isRepeatable(node.namedChild(at: 0))
        default:
            return false
        }
    }

    /// The binary operator an update or compound assignment performs.
    private static func operation(of expression: SyntaxNode) throws -> String {
        if expression.type == "update_expression" {
            if expression.children.contains(where: { $0.type == "++" }) {
                return "+"
            }
            if expression.children.contains(where: { $0.type == "--" }) {
                return "-"
            }
        } else if let text = expression.operatorText, text.hasSuffix("=") {
            return String(text.dropLast())
        }
        throw Refusal("An update of the field uses an operator that can't be rewritten.")
    }

    private static let ranks = ["byte": 1, "short": 2, "char": 2, "int": 4, "long": 5, "float": 6, "double": 7]

    /// A compound assignment or `++` casts back to the field's type on its own; the setter call has to say so.
    private static func needsCast(
        _ type: String, operation: String, value: SyntaxNode?, file: ParsedFile, url: URL,
        environment: JavaReferenceEnvironment
    ) async -> Bool {
        guard let rank = ranks[type] else {
            return false
        }
        let promoted = max(ranks["int"] ?? 4, rank)
        if value == nil || ["<<", ">>", ">>>"].contains(operation) {
            return promoted > rank
        }
        guard let value else {
            return promoted > rank
        }
        guard let valueRank = await numericRank(of: value, file: file, url: url, environment: environment) else {
            return type != "double"
        }
        return max(promoted, valueRank) > rank
    }

    private static func numericRank(
        of value: SyntaxNode, file: ParsedFile, url: URL, environment: JavaReferenceEnvironment
    ) async -> Int? {
        let node = value.unparenthesized
        if node.type.hasSuffix("integer_literal") {
            return node.text.lowercased().hasSuffix("l") ? 5 : 4
        }
        if node.type.hasSuffix("floating_point_literal") {
            return node.text.lowercased().hasSuffix("f") ? 6 : 7
        }
        if node.type == "character_literal" {
            return 2
        }
        let stubs = JavaSourceStubBuilder.build(tree: file.tree, url: url)
        let context = JavaCompletionProvider.resolutionContext(in: file.tree, fileStubs: stubs, atByteOffset: node.startByte)
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            file.tree.visibleLocals(atByteOffset: node.startByte), context: context, index: environment.index
        )
        guard let typed = await JavaExpressionTyper.typeOfExpression(node.text, locals: locals, context: context, index: environment.index),
              case .primitive(let primitive) = typed.type else { return nil }
        return ranks[primitive.rawValue]
    }

    private static func isPrimary(_ node: SyntaxNode) -> Bool {
        if node.type.hasSuffix("_literal") {
            return true
        }
        return ["identifier", "field_access", "method_invocation", "array_access", "parenthesized_expression",
                "object_creation_expression", "this", "true", "false"].contains(node.type)
    }

    private static func applying(_ rewrites: [Rewrite], to range: Range<Int>, source: String) -> String {
        var bytes = Array(Array(source.utf8)[range])
        let contained = rewrites.filter { range.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= range.upperBound }
        for rewrite in contained.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            bytes.replaceSubrange(
                (rewrite.range.lowerBound - range.lowerBound)..<(rewrite.range.upperBound - range.lowerBound),
                with: Array(rewrite.text.utf8)
            )
        }
        // Slices at node boundaries and replacement strings are valid UTF-8.
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - Source loading

    private static func declarationFileURL(declaringClass: String, index: JavaIndex, preferred: URL) async -> URL {
        if let stub = await index.classStub(qualifiedName: declaringClass), case .source(let file, _) = stub.origin {
            return file.standardizedFileURL
        }
        return preferred.standardizedFileURL
    }

    private static func declarationSource(
        for url: URL,
        preferred: String,
        preferredURL: URL,
        environment: JavaReferenceEnvironment
    ) async -> String {
        if url.standardizedFileURL == preferredURL.standardizedFileURL, !preferred.isEmpty { return preferred }
        if let openBuffer = environment.openBuffer, let buffer = await openBuffer(url), !buffer.isEmpty { return buffer }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}
