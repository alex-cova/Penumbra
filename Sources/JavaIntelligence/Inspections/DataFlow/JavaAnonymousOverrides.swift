import Foundation

/// Whether an anonymous class or a local class, declared in a file of the method's own package, overrides a package-private
/// method. Stubs do not describe those (they live inside bodies), so the inheritor table cannot list them; this reads the
/// package's source files for them. Used by `JavaCallNullness` to confirm a `.nullableIfNotOverridden` mark.
///
/// Conservative in every direction that costs a finding: a type is matched by its simple name alone (no import resolution),
/// a method by its name and parameter count, and a package with more than `maxFiles` files, or a file that cannot be read,
/// counts as overridden. A file of another package is never read: it cannot override a package-private method.
enum JavaAnonymousOverrides {
    static let maxFiles = 400

    /// - Parameters:
    ///   - declaring: the class that declares the method.
    ///   - method: the method.
    ///   - typeNames: the simple names of the declaring class and of every subtype of it (the types an anonymous class can extend).
    ///   - context: the file being analysed, whose own (possibly unsaved) text is read in place of its saved version.
    static func exists(
        overriding method: JavaMethodStub, declaredIn declaring: JavaClassStub, typeNames: Set<String>,
        index: JavaIndex, context: JavaInspectionContext
    ) async -> Bool {
        var files: [URL: String?] = [:]
        for stub in await index.classes(inPackage: declaring.packageName) {
            if case .source(let url, _) = stub.origin { files[url.standardizedFileURL] = .some(nil) }
        }
        if context.file.packageName == declaring.packageName { files[context.url.standardizedFileURL] = .some(context.source) }
        if files.count > maxFiles { return true }
        let arity = method.parameters.count
        for url in files.keys.sorted(by: { $0.path < $1.path }) {
            let text: String
            if let known = files[url] ?? nil {
                text = known
            } else if let read = try? String(contentsOf: url, encoding: .utf8) {
                text = read
            } else {
                return true
            }
            guard text.contains(method.name), typeNames.contains(where: { text.contains($0) }),
                  let tree = JavaSyntaxParser().parse(text) else { continue }
            var stack = [tree.rootNode]
            while let node = stack.popLast() {
                stack.append(contentsOf: node.namedChildren)
                let body: SyntaxNode?
                let supertypeText: String?
                switch node.type {
                case "object_creation_expression":
                    body = node.firstNamedChild(ofType: "class_body")
                    supertypeText = node.child(byFieldName: "type")?.text
                case "class_declaration":
                    // A local class is the one whose enclosing scope is a body; a member class is already a stub.
                    body = node.child(byFieldName: "body")
                    supertypeText = node.firstNamedChild(ofType: "superclass")?.namedChild(at: 0)?.text
                default:
                    continue
                }
                guard let body, let supertypeText,
                      let simple = JavaNavigationSession.typeComponents(of: supertypeText).last, typeNames.contains(simple) else { continue }
                let declares = body.namedChildren(ofType: "method_declaration").contains {
                    $0.child(byFieldName: "name")?.text == method.name && JavaSyntaxLists.parameterCount(of: $0) == arity
                }
                if declares { return true }
            }
        }
        return false
    }
}
