import EditorIntelligence
import Foundation

/// Change Method Signature: rename a method, and insert, reorder, retype, rename or remove its parameters (a
/// constructor keeps its name). The declaration of every member of the override family and every call are rewritten
/// together; uses of a renamed parameter follow it through the body, and `@param` tags follow the list.
enum JavaChangeSignature {
    static let title = "Change Method Signature"

    struct Request: Sendable {
        let newName: String
        /// The list the method should have. When nil, the two legacy fields below describe the change.
        let parameters: [JavaSignatureParameter]?
        let addParameter: (type: String, name: String, defaultValue: String)?
        let removeLastParameter: Bool
        /// The method's own header, changed on every member of the override family. Nil leaves it as it is.
        var returnType: String?
        var visibility: JavaSignatureVisibility?
        /// The complete `throws` list; `[]` removes the clause.
        var thrownTypes: [String]?
        /// Keep the old method as a delegate to the new one (callers are left alone).
        var keepsDelegate = false

        init(newName: String, parameters: [JavaSignatureParameter]) {
            self.newName = newName
            self.parameters = parameters
            addParameter = nil
            removeLastParameter = false
        }

        init(newName: String, addParameter: (type: String, name: String, defaultValue: String)?, removeLastParameter: Bool) {
            self.newName = newName
            parameters = nil
            self.addParameter = addParameter
            self.removeLastParameter = removeLastParameter
        }
    }

    /// A declaration found in its file: the node, and the list of its parameters.
    struct Declaration {
        let url: URL
        let bytes: [UInt8]
        let tree: JavaSyntaxTree
        let node: SyntaxNode
        let list: SyntaxNode
        let text: String
    }

    // MARK: - Availability

    static func suggestedParameters(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment
    ) async -> [String: String]? {
        guard let resolved = await resolveMethod(source: source, caretOffset: caretOffset, url: url, environment: environment) else {
            return nil
        }
        var current: [JavaSignatureParameter] = []
        var header: [String: String] = [:]
        if let (members, _, _) = await familyMembers(of: resolved.id, index: environment.index),
           let first = members.first, case .source(let file, _)? = first.origin,
           let text = await readText(of: file, environment: environment),
           let declaration = locate(first, in: file, text: text) {
            current = parameterList(of: declaration).enumerated().map { position, parameter in
                JavaSignatureParameter(oldIndex: position, type: parameter.type, name: parameter.name)
            }
            header["returnType"] = declaration.node.child(byFieldName: "type")?.text ?? ""
            header["visibility"] = currentVisibility(of: declaration.node).rawValue
            header["thrownTypes"] = JavaSignatureChange.jsonStrings(thrownNames(of: declaration.node))
            header["isConstructor"] = declaration.node.type == "constructor_declaration" ? "true" : "false"
            var hasInterfaceMember = false
            for member in members {
                if let stub = await environment.index.classStub(qualifiedName: member.declaringClass), stub.kind == .interfaceKind {
                    hasInterfaceMember = true
                }
            }
            header["interfaceMember"] = hasInterfaceMember ? "true" : "false"
            header["familySize"] = String(members.count)
        }
        return [
            "newName": resolved.oldName,
            "parameters": JavaSignatureChange.json(current)
        ].merging(header) { current, _ in current }
    }

    static func isAvailable(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment
    ) async -> Bool {
        await resolveMethod(source: source, caretOffset: caretOffset, url: url, environment: environment) != nil
    }

    // MARK: - Plan

    static func plan(
        source: String, caretOffset: Int, url: URL, request: Request,
        index: JavaIndex, candidates: any JavaUsageCandidateSource, roots: [URL],
        environment: JavaReferenceEnvironment, isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let resolved = await resolveMethod(source: source, caretOffset: caretOffset, url: url, environment: environment) else {
            return blocked("Place the caret on a method declaration or call.")
        }
        if let problem = JavaRenameProvider.validate(request.newName) {
            return blocked(problem)
        }
        if request.addParameter != nil && request.removeLastParameter {
            return blocked("Add a parameter or remove the last one, not both.")
        }

        let id = resolved.id
        guard let (members, declaringClass, keys) = await familyMembers(of: id, index: index) else {
            return blocked("Only methods and constructors can be changed with this refactoring.")
        }
        let oldName = resolved.oldName
        let isConstructor: Bool
        if case .constructor = id { isConstructor = true } else { isConstructor = false }
        if isConstructor, request.newName != oldName {
            return blocked("A constructor keeps the name of its class.")
        }
        if members.isEmpty {
            return blocked("\(oldName) could not be found in the project index.")
        }
        if isConstructor, let stub = await index.classStub(qualifiedName: declaringClass), stub.kind == .recordKind {
            return blocked("Change the record components to change its constructor.")
        }

        var declaringFiles: [URL] = []
        for member in members {
            guard case .source(let file, _)? = member.origin else {
                let message = member.declaringClass == declaringClass
                    ? "\(oldName) is declared in a library and cannot be changed."
                    : "\(oldName) overrides a library method (\(member.declaringClass)): cannot change."
                return blocked(message)
            }
            if isReadOnly(file) {
                let message = member.declaringClass == declaringClass
                    ? "\(oldName) is declared in generated code and cannot be changed."
                    : "\(oldName) overrides a method in generated code (\(member.declaringClass)): cannot change."
                return blocked(message)
            }
            declaringFiles.append(file.standardizedFileURL)
        }
        for member in members {
            if let stub = await index.classStub(qualifiedName: member.declaringClass), stub.kind == .annotationKind {
                return blocked("Annotation methods are not supported yet.")
            }
        }

        var interfaceClasses = Set<String>()
        for member in members {
            if let stub = await index.classStub(qualifiedName: member.declaringClass), stub.kind == .interfaceKind {
                interfaceClasses.insert(member.declaringClass)
            }
        }
        if let wanted = request.returnType {
            if isConstructor { return blocked("A constructor has no return type.") }
            if wanted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return blocked("Enter a return type.") }
        }
        if let visibility = request.visibility {
            if !interfaceClasses.isEmpty, visibility != .public { return blocked("An interface method is always public.") }
            if visibility == .private, members.count > 1 { return blocked("A method that overrides or is overridden cannot be private.") }
        }
        if let thrown = request.thrownTypes, thrown.contains(where: { !isPlausibleTypeName($0) }) {
            return blocked("Enter valid exception type names.")
        }

        // Every declaration, in the family's order: the method itself first.
        var declarations: [Declaration] = []
        for (member, file) in zip(members, declaringFiles) {
            guard let text = await readText(of: file, environment: environment),
                  let declaration = locate(member, in: file, text: text) else {
                return blocked("The declaration of \(oldName) in \(file.lastPathComponent) could not be read.")
            }
            declarations.append(declaration)
        }
        let primaryParameters = parameterList(of: declarations[0])

        // The list the method should have afterwards.
        var newParameters: [JavaSignatureParameter]
        if let list = request.parameters {
            newParameters = list
        } else {
            newParameters = primaryParameters.enumerated().map {
                JavaSignatureParameter(oldIndex: $0.offset, type: $0.element.type, name: $0.element.name)
            }
            if request.removeLastParameter {
                if newParameters.isEmpty { return blocked("\(oldName) has no parameters to remove.") }
                newParameters.removeLast()
            }
            if let add = request.addParameter {
                if let problem = JavaRefactoringText.validateIdentifier(add.name) { return blocked(problem) }
                if add.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return blocked("Enter a parameter type.") }
                if add.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return blocked("Enter a default value for existing call sites.")
                }
                newParameters.append(JavaSignatureParameter(
                    oldIndex: nil, type: add.type.trimmingCharacters(in: .whitespaces), name: add.name,
                    callSiteValue: add.defaultValue.trimmingCharacters(in: .whitespaces)
                ))
            }
        }
        if let problem = JavaSignatureChange.problem(in: newParameters, oldCount: primaryParameters.count) {
            return blocked(problem)
        }
        let listUnchanged = newParameters.count == primaryParameters.count && newParameters.enumerated().allSatisfy { position, parameter in
            parameter.oldIndex == position && parameter.name == primaryParameters[position].name
                && sameType(parameter.type, primaryParameters[position].type)
        }
        let rename = request.newName != oldName
        if request.keepsDelegate {
            if isConstructor { return blocked("A constructor cannot keep a delegate.") }
            if listUnchanged && !rename { return blocked("A delegate needs a different name or parameter list.") }
        }
        let headerChanges = !headerEdits(
            for: declarations[0], request: request, isInterfaceMember: interfaceClasses.contains(members[0].declaringClass)
        ).isEmpty
        if listUnchanged && !rename && !headerChanges {
            return blocked("Change the method name, its parameters or its header.")
        }

        var plan = WorkspaceEditPlan(title: title)
        let newKeys = newParameters.map { parameter -> String in
            if let old = parameter.oldIndex, old < keys.count, sameType(parameter.type, primaryParameters[old].type) { return keys[old] }
            return JavaTypeKeys.key(ofTypeText: parameter.type)
        }
        if rename || newKeys != keys {
            var conflictClasses = Set<String>()
            for member in members {
                if isConstructor {
                    conflictClasses.insert(member.declaringClass)
                } else {
                    conflictClasses.formUnion(await JavaMemberLookup.supertypeClosure(of: member.declaringClass, index: index))
                    conflictClasses.insert(member.declaringClass)
                }
            }
            for cls in conflictClasses.sorted() {
                guard let stub = await index.classStub(qualifiedName: cls) else { continue }
                if stub.methods.contains(where: {
                    $0.isConstructor == isConstructor && (isConstructor || $0.name == request.newName)
                        && JavaTypeKeys.keys(of: $0) == newKeys
                }) {
                    plan.warnings.append("\(cls) already declares \(request.newName)(\(newKeys.joined(separator: ", "))).")
                    break
                }
            }
        }

        var targets = [id]
        for member in members where !isConstructor {
            let memberID = JavaSymbolID.method(
                declaringClass: member.declaringClass, name: oldName, parameterKeys: JavaTypeKeys.keys(of: member.method)
            )
            if !targets.contains(memberID) { targets.append(memberID) }
        }

        let usages = await collectUsages(
            targets, oldName: oldName, declaringFiles: declaringFiles, documentURL: url,
            candidates: candidates, roots: roots, environment: environment
        )

        var entries: [WorkspaceEditPlanEntry] = []
        var seen = Set<String>()
        func append(_ entry: WorkspaceEditPlanEntry) {
            let key = "\(entry.url.path):\(entry.range.start.utf16Offset):\(entry.range.end.utf16Offset)"
            guard seen.insert(key).inserted else { return }
            entries.append(entry)
        }

        // Declarations: one per family member.
        let delegateRoots = request.keepsDelegate ? await familyRoots(members, index: index) : []
        var stillUsed: [String] = []
        for (declaration, member) in zip(declarations, members) {
            let own = JavaSyntaxLists.parameters(declaration.list)
            guard own.count == primaryParameters.count else {
                plan.warnings.append("\(declaration.url.lastPathComponent): \(oldName) has a different number of parameters, left unchanged.")
                continue
            }
            let layout = JavaListLayout(list: declaration.list, items: own, bytes: declaration.bytes)
            var pieces: [JavaListLayout.Piece] = []
            var javadoc: [JavaSignatureJavadoc.Entry] = []
            for parameter in newParameters {
                guard let old = parameter.oldIndex else {
                    pieces.append(.init("\(parameter.type) \(parameter.name)"))
                    javadoc.append(.init(oldName: nil, newName: parameter.name))
                    continue
                }
                let ownName = nameNode(of: own[old])?.text ?? ""
                let renamed = ownName == primaryParameters[old].name && parameter.name != ownName
                let retyped = !sameType(parameter.type, primaryParameters[old].type)
                let core = renamed || retyped
                    ? modifiedParameter(
                        own[old], bytes: declaration.bytes, newName: renamed ? parameter.name : nil,
                        newType: retyped ? parameter.type : nil
                    )
                    : nil
                pieces.append(layout.piece(old, core: core, bytes: declaration.bytes))
                javadoc.append(.init(oldName: ownName, newName: renamed ? parameter.name : ownName))
                if renamed, let nameNode = nameNode(of: own[old]) {
                    for use in JavaLocalUsages.usages(
                        ofDeclaration: nameNode.byteRange, file: declaration.url, source: declaration.text, tree: declaration.tree
                    ) where use.kind != .declaration {
                        append(entry(
                            url: declaration.url, byteRange: use.byteRange, oldText: ownName, newText: parameter.name,
                            source: declaration.text, description: "rename parameter", ambiguous: false, readOnly: false
                        ))
                    }
                }
            }
            for (position, parameter) in own.enumerated() where !newParameters.contains(where: { $0.oldIndex == position }) {
                guard let nameNode = nameNode(of: parameter) else { continue }
                let uses = JavaLocalUsages.usages(
                    ofDeclaration: nameNode.byteRange, file: declaration.url, source: declaration.text, tree: declaration.tree
                ).filter { $0.kind != .declaration }
                if !uses.isEmpty { stillUsed.append("\(nameNode.text) in \(declaration.url.lastPathComponent)") }
            }
            let listText = layout.render(pieces)
            if listText != declaration.list.text {
                append(entry(
                    url: declaration.url, byteRange: declaration.list.byteRange, oldText: declaration.list.text, newText: listText,
                    source: declaration.text, description: "update declaration", ambiguous: false, readOnly: false
                ))
            }
            if delegateRoots.contains(member.declaringClass) {
                let text = delegateText(
                    for: declaration, oldName: oldName, newName: request.newName, newParameters: newParameters,
                    request: request, isInterfaceMember: interfaceClasses.contains(member.declaringClass))
                let end = declaration.node.endByte
                append(entry(
                    url: declaration.url, byteRange: end..<end, oldText: "", newText: "\n\n" + indentOf(declaration) + text,
                    source: declaration.text, description: "keep old method as a delegate", ambiguous: false, readOnly: false
                ))
            }
            for edit in headerEdits(for: declaration, request: request, isInterfaceMember: interfaceClasses.contains(member.declaringClass)) {
                append(entry(
                    url: declaration.url, byteRange: edit.range, oldText: edit.oldText, newText: edit.newText,
                    source: declaration.text, description: edit.description, ambiguous: false, readOnly: false
                ))
            }
            if let comment = declaration.node.previousSibling, comment.type == "block_comment", comment.text.hasPrefix("/**"),
               let rewritten = JavaSignatureJavadoc.rewrite(comment.text, entries: javadoc), rewritten != comment.text {
                append(entry(
                    url: declaration.url, byteRange: comment.byteRange, oldText: comment.text, newText: rewritten,
                    source: declaration.text, description: "update @param tags", ambiguous: false, readOnly: false
                ))
            }
        }
        if !stillUsed.isEmpty {
            plan.warnings.append("Removed parameters are still used: \(stillUsed.joined(separator: ", ")).")
        }

        // Usages: the name, and the arguments of every call.
        var files: [String: (text: String, bytes: [UInt8], tree: JavaSyntaxTree)] = [:]
        var skippedCalls = 0
        var methodReferences = 0
        var convertedReferences = 0
        // What the header change can break at call sites: results that are used, exceptions nobody handles, calls
        // that the narrower access hides. Counted, never edited.
        var usedResults = 0
        var unhandled: [String: Int] = [:]
        var outsideScope = 0
        let oldThrown = thrownNames(of: declarations[0].node)
        var newlyThrown: [String] = []
        for name in request.thrownTypes ?? [] where !oldThrown.contains(name) {
            if await isChecked(name, index: index) { newlyThrown.append(name) }
        }
        let returnTypeChanges = request.returnType.map { wanted in
            declarations[0].node.child(byFieldName: "type").map { !sameType(wanted, $0.text) } ?? false
        } ?? false
        let currentAccess = currentVisibility(of: declarations[0].node)
        let narrowing = request.visibility.map { $0.rank < currentAccess.rank } ?? false
        let declaringPackage = JavaSourceStubBuilder.build(tree: declarations[0].tree, url: declarations[0].url).packageName
        var packages: [String: String] = [:]
        let oldArity = primaryParameters.count
        let oldVarargs = primaryParameters.last?.type.hasSuffix("...") == true
        /// Rewrites the arguments of one call: `call.list` is its argument list, or nil for an enum constant
        /// written without parentheses (`insertAt` is where they would go).
        func rewriteCall(
            _ call: (list: SyntaxNode?, insertAt: Int?), url: URL,
            file: (text: String, bytes: [UInt8], tree: JavaSyntaxTree), ambiguous: Bool, readOnly: Bool
        ) {
        let arguments = JavaSyntaxLists.arguments(call.list)
        let matches = oldVarargs ? arguments.count >= oldArity - 1 : arguments.count == oldArity
        guard matches else {
            skippedCalls += 1
            return
        }
        let layout = call.list.map { JavaListLayout(list: $0, items: arguments, bytes: file.bytes) }
        func argument(_ position: Int) -> JavaListLayout.Piece {
            layout?.piece(position, bytes: file.bytes) ?? .init("")
        }
        var pieces: [JavaListLayout.Piece] = []
        for parameter in newParameters {
            guard let old = parameter.oldIndex else {
                let value = parameter.callSiteValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { pieces.append(.init(value)) }
                continue
            }
            if oldVarargs, old == oldArity - 1 {
                pieces += arguments.indices.dropFirst(old).map { argument($0) }
            } else {
                pieces.append(argument(old))
            }
        }
        if let list = call.list, let layout {
            let newText = layout.render(pieces)
            if newText != list.text {
                append(entry(
                    url: url, byteRange: list.byteRange, oldText: list.text, newText: newText,
                    source: file.text, description: "update call site", ambiguous: ambiguous, readOnly: readOnly
                ))
            }
        } else if let insertAt = call.insertAt, oldArity == 0 {
            let values = pieces.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: ", ")
            append(entry(
                url: url, byteRange: insertAt..<insertAt, oldText: "", newText: "(\(values))",
                source: file.text, description: "update call site", ambiguous: ambiguous, readOnly: readOnly
            ))
        }
        }

        for usage in usages {
            let readOnly = isReadOnly(usage.url)
            let ambiguous = usage.confidence == .ambiguous
            let path = usage.url.standardizedFileURL.path
            if files[path] == nil {
                guard let text = await readText(of: usage.url, environment: environment),
                      let tree = JavaSyntaxParser().parse(text) else { continue }
                files[path] = (text, Array(text.utf8), tree)
            }
            guard let file = files[path] else { continue }
            let node = file.tree.node(atByteOffset: usage.byteRange.lowerBound)
            guard node.byteRange == usage.byteRange else { continue }

            // A method reference keeps the functional interface's old shape, so it becomes a lambda of that shape.
            if usage.kind == .methodReference, !listUnchanged, !request.keepsDelegate, !oldVarargs,
               let reference = node.parent, reference.type == "method_reference",
               let lambda = lambdaForReference(
                   reference, oldArity: oldArity, isStatic: members[0].method.modifiers.contains(.staticFlag),
                   newName: request.newName, newParameters: newParameters, source: file.text
               ) {
                append(entry(
                    url: usage.url, byteRange: reference.byteRange, oldText: reference.text, newText: lambda,
                    source: file.text, description: "method reference to lambda", ambiguous: ambiguous, readOnly: readOnly
                ))
                convertedReferences += 1
                continue
            }
            if rename, usage.kind == .declaration || !request.keepsDelegate {
                append(entry(
                    url: usage.url, byteRange: usage.byteRange, oldText: oldName, newText: request.newName,
                    source: file.text, description: "rename", ambiguous: ambiguous, readOnly: readOnly
                ))
            }
            if usage.kind == .declaration { continue }
            // Callers keep calling the old method, which is now the delegate.
            if request.keepsDelegate { continue }
            if usage.kind != .methodReference {
                if returnTypeChanges, let call = node.parent, call.type == "method_invocation", call.parent?.type != "expression_statement" {
                    usedResults += 1
                }
                for name in newlyThrown where !handles(name, at: node) { unhandled[name, default: 0] += 1 }
                if narrowing, let target = request.visibility {
                    if target == .private, usage.url.standardizedFileURL != declarations[0].url { outsideScope += 1 }
                    if target == .packagePrivate {
                        let package = packages[path] ?? JavaSourceStubBuilder.build(tree: file.tree, url: usage.url).packageName
                        packages[path] = package
                        if package != declaringPackage { outsideScope += 1 }
                    }
                }
            }
            if listUnchanged { continue }
            if usage.kind == .methodReference {
                methodReferences += 1
                continue
            }
            if let call = callArguments(of: node) {
                rewriteCall(call, url: usage.url, file: file, ambiguous: ambiguous, readOnly: readOnly)
            }
        }
        // An enum constant is not a usage of its constructor to the search (its name is a field), but it can only be
        // written in its own enum, so the arguments are found there.
        if isConstructor, !listUnchanged, let enumNode = enclosingEnumDeclaration(of: declarations[0].node),
           let body = enumNode.child(byFieldName: "body") {
            let declaration = declarations[0]
            let others = body.namedChildren(ofType: "constructor_declaration").filter {
                $0.startByte != declaration.node.startByte && JavaSyntaxLists.parameterCount(of: $0) == oldArity
            }
            for constant in body.namedChildren(ofType: "enum_constant") {
                guard let name = constant.child(byFieldName: "name") else { continue }
                let list = constant.child(byFieldName: "arguments")
                rewriteCall(
                    (list, list == nil ? name.endByte : nil), url: declaration.url,
                    file: (declaration.text, declaration.bytes, declaration.tree), ambiguous: !others.isEmpty, readOnly: false
                )
            }
        }
        if skippedCalls > 0 {
            plan.warnings.append("\(skippedCalls) call\(skippedCalls == 1 ? "" : "s") could not be matched to the parameters and \(skippedCalls == 1 ? "was" : "were") left unchanged.")
        }
        if usedResults > 0 {
            plan.warnings.append("\(usedResults) call site\(usedResults == 1 ? " uses" : "s use") the result and may no longer compile with the new return type.")
        }
        for name in unhandled.keys.sorted() {
            let count = unhandled[name] ?? 0
            plan.warnings.append("\(count) call site\(count == 1 ? " does" : "s do") not handle \(name); add a catch or a throws.")
        }
        if outsideScope > 0 {
            plan.warnings.append("\(outsideScope) call site\(outsideScope == 1 ? " is" : "s are") outside the new access scope and will not compile.")
        }
        if convertedReferences > 0 {
            plan.warnings.append("\(convertedReferences) method reference\(convertedReferences == 1 ? " was" : "s were") rewritten as a lambda of the old shape.")
        }
        if methodReferences > 0, !listUnchanged {
            plan.warnings.append(
                "\(methodReferences) method reference\(methodReferences == 1 ? "" : "s") may no longer compile. "
                    + "References on a variable, a field or an expression are left as they are: a lambda would read it again on every call, "
                    + "where the reference reads it once."
            )
        }

        if rename, !request.keepsDelegate {
            let isStatic = members.contains { $0.method.modifiers.contains(.staticFlag) }
            if isStatic {
                for file in await staticImportFiles(
                    owners: members.map(\.declaringClass), member: oldName, declaringFiles: declaringFiles,
                    candidates: candidates, roots: roots, environment: environment
                ) {
                    guard let text = await readText(of: file, environment: environment) else { continue }
                    for owner in Set(members.map(\.declaringClass)) {
                        for usage in JavaRenameProvider.staticImportUsages(owner: owner, member: oldName, in: text, url: file) {
                            append(entry(
                                url: file, byteRange: usage.byteRange, oldText: oldName, newText: request.newName,
                                source: text, description: "update static import", ambiguous: false, readOnly: isReadOnly(file)
                            ))
                        }
                    }
                }
            }
        }

        entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        plan.entries = entries
        if entries.contains(where: \.isReadOnly) {
            plan.warnings.append("Some usages are in generated files and will not be changed.")
        }
        let ambiguous = entries.filter(\.isAmbiguous).count
        if ambiguous > 0 {
            plan.warnings.append(
                "\(ambiguous) call site\(ambiguous == 1 ? "" : "s") could not be resolved exactly and will not be changed unless selected."
            )
        }
        return plan
    }

    // MARK: - Resolution

    private struct ResolvedMethod {
        let id: JavaSymbolID
        let oldName: String
    }

    private static func resolveMethod(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment
    ) async -> ResolvedMethod? {
        guard let tokenRange = identifierRange(at: caretOffset, in: source) else { return nil }
        guard let id = await JavaSymbolIdentity.symbolID(
            at: caretOffset, in: source, url: url, environment: environment
        ) else { return nil }
        switch id {
        case .method, .constructor: break
        default: return nil
        }
        let name = text(of: tokenRange, in: source)
        guard id.simpleName == name else { return nil }
        if let tree = JavaSyntaxParser().parse(source) {
            let byte = JavaNavigationText.utf8ByteOffset(forUTF16Offset: caretOffset, in: source)
            if isAnnotationElement(tree.node(atByteOffset: byte), in: tree) { return nil }
        }
        return ResolvedMethod(id: id, oldName: name)
    }

    private static func isAnnotationElement(_ node: SyntaxNode, in tree: JavaSyntaxTree) -> Bool {
        var current: SyntaxNode? = node
        while let next = current {
            if next.type == "annotation_type_element_declaration" { return true }
            if next.type == "method_declaration" || next.type == "method_invocation" { return false }
            current = next.parent
        }
        return false
    }

    private static func identifierRange(at offset: Int, in source: String) -> Range<Int>? {
        guard let tree = JavaSyntaxParser().parse(source) else { return nil }
        let byteOffset = JavaNavigationText.utf8ByteOffset(forUTF16Offset: offset, in: source)
        func isName(_ node: SyntaxNode) -> Bool { node.type == "identifier" || node.type == "type_identifier" }
        let leaf = tree.node(atByteOffset: byteOffset)
        if leaf.byteRange.contains(byteOffset), isName(leaf) { return leaf.byteRange }
        let before = tree.node(atByteOffset: max(0, byteOffset - 1))
        guard isName(before), before.byteRange.upperBound == byteOffset else { return nil }
        return before.byteRange
    }

    // MARK: - Usages

    private static func collectUsages(
        _ targets: [JavaSymbolID], oldName: String, declaringFiles: [URL], documentURL: URL,
        candidates: any JavaUsageCandidateSource, roots: [URL], environment: JavaReferenceEnvironment
    ) async -> [JavaUsage] {
        let extra = declaringFiles + [documentURL.standardizedFileURL]
        let searchRoots = roots.isEmpty ? extra : roots
        var usages: [JavaUsage] = []
        var seenFiles = Set<String>()
        for target in targets {
            let found = await JavaUsageSearch.collect(
                target, candidates: candidates, roots: searchRoots, environment: environment, includeDeclarations: true
            )
            usages += found
            for usage in found { seenFiles.insert(usage.url.standardizedFileURL.path) }
        }
        for file in extra where seenFiles.insert(file.path).inserted {
            guard let text = await readText(of: file, environment: environment) else { continue }
            for target in targets {
                usages += await JavaFileUsageResolver.usages(of: target, source: text, url: file, environment: environment)
            }
        }
        var seen = Set<String>()
        return usages.filter { usage in
            let key = "\(usage.url.path):\(usage.byteRange.lowerBound)"
            return seen.insert(key).inserted
        }
    }

    private static func staticImportFiles(
        owners: [String], member: String, declaringFiles: [URL],
        candidates: any JavaUsageCandidateSource, roots: [URL], environment: JavaReferenceEnvironment
    ) async -> [URL] {
        let searchRoots = roots.isEmpty ? declaringFiles : roots
        var files = Set(await candidates.candidateFiles(containing: member, in: searchRoots).map(\.standardizedFileURL))
        for file in declaringFiles { files.insert(file) }
        var result: [URL] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let text = await readText(of: file, environment: environment), text.contains("import static") else { continue }
            result.append(file)
        }
        return result
    }

    // MARK: - Declarations and calls

    /// The method or constructor family `id` denotes, with its declaring class and parameter keys. The method itself
    /// comes first. A constructor is its own family.
    private static func familyMembers(
        of id: JavaSymbolID, index: JavaIndex
    ) async -> (members: [JavaMethodFamilyMember], declaringClass: String, keys: [String])? {
        switch id {
        case .method(let declaringClass, _, let keys):
            return (await JavaMethodFamily.members(of: id, index: index), declaringClass, keys)
        case .constructor(let declaringClass, let keys):
            guard let stub = await index.classStub(qualifiedName: declaringClass),
                  let constructor = stub.methods.first(where: { $0.isConstructor && JavaTypeKeys.keys(of: $0) == keys }) else {
                return ([], declaringClass, keys)
            }
            return ([JavaMethodFamilyMember(declaringClass: declaringClass, method: constructor, origin: stub.origin)], declaringClass, keys)
        default:
            return nil
        }
    }

    /// The declaration of `member` in `text`: the method or constructor of that name and arity in the member's class
    /// (keys decide between overloads; a type variable's key is `Object` in a stub and its own name in source).
    private static func locate(_ member: JavaMethodFamilyMember, in file: URL, text: String) -> Declaration? {
        guard let tree = JavaSyntaxParser().parse(text) else { return nil }
        let className = member.declaringClass.split(separator: ".").last.map(String.init) ?? member.declaringClass
        let wantedKeys = JavaTypeKeys.keys(of: member.method)
        var matches: [SyntaxNode] = []
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "method_declaration" || node.type == "constructor_declaration" {
                let isConstructor = node.type == "constructor_declaration"
                if isConstructor == member.method.isConstructor,
                   node.child(byFieldName: "name")?.text == (isConstructor ? className : member.method.name),
                   JavaSyntaxLists.parameterCount(of: node) == wantedKeys.count,
                   enclosingTypeName(of: node) == className {
                    matches.append(node)
                }
            }
            stack.append(contentsOf: node.children)
        }
        let node = matches.first { JavaTypeKeys.keys(of: $0) == wantedKeys } ?? matches.first
        guard let node, let list = node.child(byFieldName: "parameters") else { return nil }
        return Declaration(url: file.standardizedFileURL, bytes: Array(text.utf8), tree: tree, node: node, list: list, text: text)
    }

    private static func enclosingTypeName(of node: SyntaxNode) -> String? {
        var current = node.parent
        while let next = current {
            if ["class_declaration", "interface_declaration", "enum_declaration", "record_declaration"].contains(next.type) {
                return next.child(byFieldName: "name")?.text
            }
            current = next.parent
        }
        return nil
    }

    private static func enclosingEnumDeclaration(of node: SyntaxNode) -> SyntaxNode? {
        var current = node.parent
        while let next = current {
            if next.type == "enum_declaration" { return next }
            current = next.parent
        }
        return nil
    }

    /// The leading whitespace of the line `declaration` starts on.
    static func indentOf(_ declaration: Declaration) -> String {
        var lineStart = declaration.node.startByte
        while lineStart > 0, declaration.bytes[lineStart - 1] != 0x0A { lineStart -= 1 }
        var end = lineStart
        while end < declaration.node.startByte, declaration.bytes[end] == 0x20 || declaration.bytes[end] == 0x09 { end += 1 }
        return String(decoding: declaration.bytes[lineStart..<end], as: UTF8.self)
    }

    private static func parameterList(of declaration: Declaration) -> [(name: String, type: String)] {
        JavaSyntaxLists.parameters(declaration.list).map { (nameNode(of: $0)?.text ?? "", typeText(of: $0)) }
    }

    private static func nameNode(of parameter: SyntaxNode) -> SyntaxNode? {
        parameter.child(byFieldName: "name")
            ?? parameter.firstNamedChild(ofType: "variable_declarator")?.child(byFieldName: "name")
    }

    private static func typeNode(of parameter: SyntaxNode) -> SyntaxNode? {
        parameter.child(byFieldName: "type")
            ?? parameter.namedChildren.first { !["modifiers", "variable_declarator", "line_comment", "block_comment"].contains($0.type) }
    }

    /// The type as written, `...` included for a varargs parameter.
    private static func typeText(of parameter: SyntaxNode) -> String {
        var text = typeNode(of: parameter)?.text ?? ""
        if let dimensions = parameter.child(byFieldName: "dimensions") { text += dimensions.text }
        if parameter.type == "spread_parameter", !text.hasSuffix("...") { text += "..." }
        return text
    }

    static func sameType(_ a: String, _ b: String) -> Bool {
        func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        return squeezed(a) == squeezed(b)
    }

    /// `parameter` with its name and/or type replaced, keeping modifiers, annotations and anything else around them.
    private static func modifiedParameter(
        _ parameter: SyntaxNode, bytes: [UInt8], newName: String?, newType: String?
    ) -> [UInt8] {
        var core = Array(bytes[parameter.byteRange])
        let base = parameter.startByte
        var edits: [(range: Range<Int>, text: [UInt8])] = []
        if let newName, let name = nameNode(of: parameter) {
            edits.append(((name.startByte - base)..<(name.endByte - base), Array(newName.utf8)))
        }
        if let newType, let type = typeNode(of: parameter), let name = nameNode(of: parameter) {
            edits.append(((type.startByte - base)..<(name.startByte - base), Array("\(newType.trimmingCharacters(in: .whitespaces)) ".utf8)))
        }
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            core.replaceSubrange(edit.range, with: edit.text)
        }
        return core
    }

    /// The argument list a name at `node` is called with: a method call, `new T(...)`, `this(...)`/`super(...)` or an
    /// enum constant. `insertAt` is where an enum constant without parentheses would get them.
    private static func callArguments(of node: SyntaxNode) -> (list: SyntaxNode?, insertAt: Int?)? {
        guard let parent = node.parent else { return nil }
        switch parent.type {
        case "method_invocation":
            guard parent.child(byFieldName: "name")?.byteRange == node.byteRange else { return nil }
            return (parent.child(byFieldName: "arguments"), nil)
        case "explicit_constructor_invocation":
            return (parent.child(byFieldName: "arguments"), nil)
        case "enum_constant":
            guard parent.child(byFieldName: "name")?.byteRange == node.byteRange else { return nil }
            let list = parent.child(byFieldName: "arguments")
            return (list, list == nil ? node.endByte : nil)
        default:
            var type = node
            while let up = type.parent, ["generic_type", "scoped_type_identifier", "annotated_type"].contains(up.type) { type = up }
            guard let creation = type.parent, creation.type == "object_creation_expression",
                  creation.child(byFieldName: "type")?.byteRange == type.byteRange else { return nil }
            return (creation.child(byFieldName: "arguments"), nil)
        }
    }

    // MARK: - Helpers

    private static func entry(
        url: URL, byteRange: Range<Int>, oldText: String, newText: String, source: String,
        description: String, ambiguous: Bool, readOnly: Bool
    ) -> WorkspaceEditPlanEntry {
        JavaRefactoringText.planEntry(
            url: url, byteRange: byteRange, oldText: oldText, newText: newText, source: source, description: description
        ).withFlags(ambiguous: ambiguous, readOnly: readOnly)
    }

    private static func readText(of file: URL, environment: JavaReferenceEnvironment) async -> String? {
        if let reader = environment.openBuffer, let text = await reader(file) { return text }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    private static func text(of byteRange: Range<Int>, in source: String) -> String {
        String(decoding: Array(source.utf8)[byteRange], as: UTF8.self)
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}

private extension WorkspaceEditPlanEntry {
    func withFlags(ambiguous: Bool, readOnly: Bool) -> WorkspaceEditPlanEntry {
        WorkspaceEditPlanEntry(
            id: id, url: url, range: range, oldText: oldText, newText: newText, lineText: lineText,
            description: description, isAmbiguous: ambiguous, isReadOnly: readOnly
        )
    }
}
