import EditorIntelligence
import Foundation

/// Extract Interface: a new top-level interface from the public instance methods of a class, enum or record. The
/// interface lands beside the class (same source root) in the package the user picks, the class gets `implements`
/// and `@Override` on the methods it hands over, and, when asked, ``JavaUseInterface`` retypes locals, parameters and
/// private fields that only use those methods.
///
/// Methods only: constants, nested types and static members stay where they are. A class's type parameters are
/// copied to the interface unchanged, so `Box<Integer>` can become `Boxy<Integer>` wherever it is replaced.
enum JavaExtractInterface {
    static let title = "Extract Interface"

    struct Request: Sendable {
        let interfaceName: String
        let targetPackage: String
        /// Ids (``JavaExtractInterfaceMember/id``) of the methods to extract.
        let members: Set<String>
        let useInterface: Bool
        let copyJavadoc: Bool
    }

    /// What the form needs: the suggested name, the package, and every method that could be extracted.
    struct Options {
        let className: String
        let packageName: String
        let members: [JavaExtractInterfaceMember]
    }

    /// The class being extracted from, parsed.
    struct Loaded {
        let stub: JavaClassStub
        let url: URL
        let text: String
        let bytes: [UInt8]
        let tree: JavaSyntaxTree
        let node: SyntaxNode
    }

    struct Method {
        let node: SyntaxNode
        let id: String
        let name: String
        let arity: Int
        let isEligible: Bool
        let isObjectMethod: Bool
    }

    // MARK: - Availability

    static func options(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> Options? {
        guard let loaded = await load(source: source, caretOffset: caretOffset, url: url, environment: environment, index: index) else {
            return nil
        }
        let eligible = methods(of: loaded.node).filter(\.isEligible)
        guard !eligible.isEmpty else { return nil }
        return Options(
            className: loaded.stub.simpleName, packageName: loaded.stub.packageName,
            members: eligible.map {
                JavaExtractInterfaceMember(id: $0.id, signature: displaySignature(of: $0.node), isSelected: !$0.isObjectMethod)
            }
        )
    }

    static func load(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> Loaded? {
        guard let resolved = await JavaMoveClass.resolveTopLevelType(
            source: source, caretOffset: caretOffset, url: url, environment: environment, index: index
        ), [.classKind, .enumKind, .recordKind].contains(resolved.stub.kind),
              let text = await JavaMoveClass.readText(of: resolved.declaringURL, environment: environment),
              let tree = JavaSyntaxParser().parse(text),
              let node = tree.rootNode.namedChildren.first(where: {
                  JavaTypeMembers.typeDeclarations.contains($0.type) && $0.child(byFieldName: "name")?.text == resolved.stub.simpleName
              }) else { return nil }
        return Loaded(stub: resolved.stub, url: resolved.declaringURL, text: text, bytes: Array(text.utf8), tree: tree, node: node)
    }

    // MARK: - Members

    static func methods(of type: SyntaxNode) -> [Method] {
        JavaTypeMembers.methods(of: type).compactMap { node in
            guard let name = node.child(byFieldName: "name")?.text else { return nil }
            let keys = JavaTypeKeys.keys(of: node)
            let tokens = Set(node.firstNamedChild(ofType: "modifiers")?.children.map(\.type) ?? [])
            let isObject = (name == "toString" && keys.isEmpty) || (name == "hashCode" && keys.isEmpty)
                || (name == "equals" && keys == ["Object"])
            return Method(
                node: node, id: "\(name)(\(keys.joined(separator: ",")))", name: name, arity: keys.count,
                isEligible: tokens.contains("public") && !tokens.contains("static"), isObjectMethod: isObject
            )
        }
    }

    /// `int apply(int x)` without annotations, `throws` clause kept: how a method reads in the form.
    static func displaySignature(of method: SyntaxNode) -> String {
        String(declaration(of: method).head.dropLast())
    }

    /// The annotations to keep (everything but `@Override`) and the declaration without modifiers or body.
    private static func declaration(of method: SyntaxNode) -> (annotations: [String], head: String) {
        let annotations = (method.firstNamedChild(ofType: "modifiers")?.children ?? [])
            .filter { $0.type == "marker_annotation" || $0.type == "annotation" }
            .map(\.text)
            .filter { $0.trimmingCharacters(in: .whitespaces) != "@Override" }
        var head = ""
        if let parameters = method.firstNamedChild(ofType: "type_parameters") { head += parameters.text + " " }
        head += (method.child(byFieldName: "type")?.text ?? "void") + " " + (method.child(byFieldName: "name")?.text ?? "")
        head += method.child(byFieldName: "parameters")?.text ?? "()"
        if let dimensions = method.child(byFieldName: "dimensions") { head += dimensions.text }
        if let throwsClause = method.firstNamedChild(ofType: "throws") { head += " " + throwsClause.text }
        return (annotations, head + ";")
    }

    // MARK: - Plan

    static func plan(
        source: String, caretOffset: Int, url: URL, request: Request,
        index: JavaIndex, candidates: any JavaUsageCandidateSource, roots: [URL],
        environment: JavaReferenceEnvironment, isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let loaded = await load(source: source, caretOffset: caretOffset, url: url, environment: environment, index: index) else {
            return blocked("Place the caret on the name of a top-level class, enum or record.")
        }
        if let problem = JavaRefactoringText.validateIdentifier(request.interfaceName) { return blocked(problem) }
        if let problem = RenameTarget.validatePackageName(request.targetPackage) { return blocked(problem) }
        if isReadOnly(loaded.url) { return blocked("\(loaded.stub.simpleName) is declared in generated code and cannot be changed.") }

        let all = methods(of: loaded.node)
        let chosen = all.filter { $0.isEligible && request.members.contains($0.id) }
        if chosen.isEmpty { return blocked("Choose at least one public method for the interface.") }
        let unknown = request.members.subtracting(chosen.map(\.id))
        if !unknown.isEmpty { return blocked("\(unknown.sorted().joined(separator: ", ")) cannot be part of the interface.") }

        let targetPackage = request.targetPackage.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldPackage = loaded.stub.packageName
        let interfaceQualified = targetPackage.isEmpty ? request.interfaceName : "\(targetPackage).\(request.interfaceName)"
        if interfaceQualified == loaded.stub.qualifiedName {
            return blocked("The interface needs a name other than the class's.")
        }
        if await index.classStub(qualifiedName: interfaceQualified) != nil {
            return blocked("A type named \(request.interfaceName) already exists in \(targetPackage.isEmpty ? "the default package" : "package \(targetPackage)").")
        }
        let root = JavaMoveClass.sourceRoot(of: loaded.url, packageName: oldPackage).standardizedFileURL
        let newURL = JavaMoveClass.targetFileURL(root: root, targetPackage: targetPackage, simpleName: request.interfaceName)
        if FileManager.default.fileExists(atPath: newURL.path) {
            return blocked("\(newURL.lastPathComponent) already exists at the destination.")
        }

        var plan = WorkspaceEditPlan(title: title)
        let typeParameters = typeParameterNames(of: loaded.node)
        var sourceWarnings: [String] = []
        let interfaceText = await interfaceSource(
            loaded: loaded, chosen: chosen, request: request, targetPackage: targetPackage, typeParameters: typeParameters,
            index: index, warnings: &sourceWarnings
        )
        plan.warnings += sourceWarnings
        plan.fileCreations = [(newURL, interfaceText)]

        // The interface as the index will know it, so each file's import decision is the usual one.
        let interfaceStub = JavaSourceStubBuilder.build(source: plan.fileCreations[0].contents, url: newURL).classes.first
        let implementsName = typeParameters.isEmpty ? request.interfaceName : "\(request.interfaceName)<\(typeParameters.joined(separator: ", "))>"

        var seen = Set<String>()
        func append(_ entry: WorkspaceEditPlanEntry) {
            guard seen.insert("\(entry.url.path):\(entry.range.start.utf16Offset):\(entry.range.end.utf16Offset):\(entry.newText)").inserted else { return }
            plan.entries.append(entry)
        }

        // The class: implements, @Override, and the interface's import.
        if let entry = implementsEntry(loaded: loaded, implementsName: implementsName) { append(entry) }
        for method in chosen where !hasOverride(method.node) {
            append(overrideEntry(for: method.node, loaded: loaded))
        }
        var classImport: JavaImportInserter.Decision = .none
        if let interfaceStub {
            let fileStubs = JavaSourceStubBuilder.build(tree: loaded.tree, url: loaded.url)
            classImport = JavaImportInserter(text: loaded.text, bytes: loaded.bytes, tree: loaded.tree, fileStubs: fileStubs).decision(for: interfaceStub)
            if case .addImport(let edit) = classImport {
                append(importEntry(edit, url: loaded.url, text: loaded.text, name: interfaceQualified))
            }
        }

        if request.useInterface, let interfaceStub {
            let selected = chosen.map { ($0.name, $0.arity) }
            let context = JavaUseInterface.Context(
                classQualifiedName: loaded.stub.qualifiedName, classSimpleName: loaded.stub.simpleName,
                interfaceName: request.interfaceName, interfaceQualifiedName: interfaceQualified, interfaceStub: interfaceStub,
                selectedCalls: Set(selected.map { "\($0.0)/\($0.1)" }),
                classMethodNames: Dictionary(grouping: all, by: \.name).mapValues { Set($0.map(\.arity)) },
                selectedMethodNames: Set(selected.map(\.0)),
                extractedDeclarations: Set(chosen.map(\.node.startByte)), classFile: loaded.url
            )
            let searchRoots = roots.isEmpty ? [loaded.url] : roots
            var files = Set(await candidates.candidateFiles(containing: loaded.stub.simpleName, in: searchRoots).map(\.standardizedFileURL))
            files.insert(loaded.url.standardizedFileURL)
            files.insert(url.standardizedFileURL)
            let result = await JavaUseInterface.entries(
                context: context, files: files.sorted { $0.path < $1.path }, classImport: classImport,
                index: index, environment: environment, isReadOnly: isReadOnly
            )
            for entry in result.entries { append(entry) }
            if result.converted > 0 || result.kept > 0 {
                plan.warnings.append(
                    "\(request.interfaceName) replaces \(loaded.stub.simpleName) in \(result.converted) declaration\(result.converted == 1 ? "" : "s")"
                        + (result.kept > 0 ? "; \(result.kept) more use members the interface does not have and stay as they are." : ".")
                )
            }
        }

        plan.entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        return plan
    }

    // MARK: - The new file

    /// The interface's source. `warnings` gets a note for each thing the copy could not keep intact.
    private static func interfaceSource(
        loaded: Loaded, chosen: [Method], request: Request, targetPackage: String, typeParameters: [String],
        index: JavaIndex, warnings: inout [String]
    ) async -> String {
        let indent = "    "
        var members: [String] = []
        var signatureText = ""
        for method in chosen {
            let parts = declaration(of: method.node)
            var lines: [String] = []
            if request.copyJavadoc, let comment = method.node.previousSibling, comment.type == "block_comment", comment.text.hasPrefix("/**") {
                lines += reindented(comment.text, with: indent)
            }
            lines += parts.annotations.map { indent + $0 }
            lines.append(indent + parts.head)
            members.append(lines.joined(separator: "\n"))
            signatureText += " " + parts.head + " " + parts.annotations.joined(separator: " ")
        }

        // Names the signatures mention, to bring the right imports along.
        let used = identifiers(in: signatureText)
        let list = JavaImportList(tree: loaded.tree)
        var imports: [String] = []
        for entry in list.entries where !entry.isStatic {
            let last = entry.qualifiedName.split(separator: ".").last.map(String.init) ?? ""
            if entry.isOnDemand {
                imports.append("import \(entry.qualifiedName).*;")
            } else if used.contains(last) {
                imports.append("import \(entry.qualifiedName);")
            }
        }
        let nested = Set(loaded.node.child(byFieldName: "body")?.namedChildren
            .filter { JavaTypeMembers.typeDeclarations.contains($0.type) || $0.type == "interface_declaration" }
            .compactMap { $0.child(byFieldName: "name")?.text } ?? [])
        let mentionedNested = used.intersection(nested).subtracting(typeParameters)
        if !mentionedNested.isEmpty {
            warnings.append("\(mentionedNested.sorted().joined(separator: ", ")) is declared inside \(loaded.stub.simpleName); qualify it in the interface.")
        }
        let samePackage = loaded.stub.packageName
        let needsSamePackageImports = targetPackage != samePackage
        let sameNames = used.subtracting(typeParameters).subtracting(nested)

        let headerName = request.interfaceName + (loaded.node.firstNamedChild(ofType: "type_parameters").map { $0.text } ?? "")
        let visibility = (loaded.node.firstNamedChild(ofType: "modifiers")?.children.contains { $0.type == "public" } ?? false) ? "public " : ""

        // Types of the class's own package that the signatures use need an import once the interface leaves it.
        var extra: [String] = []
        if needsSamePackageImports {
            for name in sameNames.sorted() {
                let qualified = samePackage.isEmpty ? name : "\(samePackage).\(name)"
                if imports.contains("import \(qualified);") { continue }
                if await index.classStub(qualifiedName: qualified) != nil { extra.append("import \(qualified);") }
            }
        }
        var text = targetPackage.isEmpty ? "" : "package \(targetPackage);\n\n"
        let allImports = imports + extra
        if !allImports.isEmpty { text += allImports.joined(separator: "\n") + "\n\n" }
        text += "\(visibility)interface \(headerName) {\n" + members.joined(separator: "\n\n") + "\n}\n"
        return text
    }

    /// A Javadoc comment re-indented to `indent`: its first line starts the block, the rest align under the `*`.
    private static func reindented(_ comment: String, with indent: String) -> [String] {
        comment.components(separatedBy: "\n").enumerated().map { position, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return position == 0 ? indent + trimmed : indent + " " + trimmed
        }
    }

    private static func identifiers(in text: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: #"[A-Za-z_$][\w$]*"#) else { return [] }
        let ns = text as NSString
        return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) })
    }

    static func typeParameterNames(of type: SyntaxNode) -> [String] {
        (type.firstNamedChild(ofType: "type_parameters")?.namedChildren ?? [])
            .filter { $0.type == "type_parameter" }
            .compactMap { $0.firstNamedChild(ofType: "type_identifier")?.text ?? $0.namedChild(at: 0)?.text }
    }

    // MARK: - Edits to the class

    private static func hasOverride(_ method: SyntaxNode) -> Bool {
        (method.firstNamedChild(ofType: "modifiers")?.children ?? []).contains {
            ($0.type == "marker_annotation" || $0.type == "annotation") && $0.text.trimmingCharacters(in: .whitespaces) == "@Override"
        }
    }

    private static func overrideEntry(for method: SyntaxNode, loaded: Loaded) -> WorkspaceEditPlanEntry {
        let start = method.startByte
        var lineStart = start
        while lineStart > 0, loaded.bytes[lineStart - 1] != 10 { lineStart -= 1 }
        let before = loaded.bytes[lineStart..<start]
        let ownLine = before.allSatisfy { $0 == 32 || $0 == 9 }
        let insertion = ownLine ? "@Override\n" + String(decoding: before, as: UTF8.self) : "@Override "
        return JavaRefactoringText.planEntry(
            url: loaded.url, byteRange: start..<start, oldText: "", newText: insertion, source: loaded.text, description: "add @Override"
        )
    }

    private static func implementsEntry(loaded: Loaded, implementsName: String) -> WorkspaceEditPlanEntry? {
        let node = loaded.node
        if let list = node.child(byFieldName: "interfaces")?.firstNamedChild(ofType: "type_list"),
           let last = list.namedChildren.last(where: { $0.type != "line_comment" && $0.type != "block_comment" }) {
            return JavaRefactoringText.planEntry(
                url: loaded.url, byteRange: last.endByte..<last.endByte, oldText: "", newText: ", \(implementsName)",
                source: loaded.text, description: "implement the interface"
            )
        }
        let anchor: SyntaxNode?
        switch node.type {
        case "record_declaration":
            anchor = node.child(byFieldName: "parameters") ?? node.child(byFieldName: "name")
        default:
            anchor = node.child(byFieldName: "superclass") ?? node.firstNamedChild(ofType: "type_parameters") ?? node.child(byFieldName: "name")
        }
        guard let anchor else { return nil }
        return JavaRefactoringText.planEntry(
            url: loaded.url, byteRange: anchor.endByte..<anchor.endByte, oldText: "", newText: " implements \(implementsName)",
            source: loaded.text, description: "implement the interface"
        )
    }

    static func importEntry(_ edit: TextEdit, url: URL, text: String, name: String) -> WorkspaceEditPlanEntry {
        WorkspaceEditPlanEntry(
            url: url.standardizedFileURL, range: edit.range, oldText: "", newText: edit.replacement, lineText: "",
            description: "import \(name)"
        )
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}
