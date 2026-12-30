import EditorIntelligence
import Foundation

/// A simple type name that two (or more) on-demand imports both provide: JLS 6.5.2 makes the
/// reference ambiguous — a compile error — and the resolver leaves it `.unresolved` instead of
/// picking the first match, so this rule is what tells the user.
///
/// Only names actually referenced in type position report, and only when the colliding
/// candidates both exist in the index. A single provider stays silent (that resolves fine),
/// and so does a name no import provides (the unresolved-type rule owns that).
enum JavaAmbiguousImportInspection: JavaTypedInspection {
    static let rule = JavaInspectionRule.ambiguousImport
    static let nodeTypes: Set<String> = ["type_identifier"]

    static func check(nodes: [SyntaxNode], context: JavaInspectionContext, report: (JavaInspection) -> Void) async {
        let imports = JavaImportList(tree: context.tree).entries.filter { $0.isOnDemand && !$0.isStatic }
        guard imports.count > 1 else { return }
        var providers: [String: [String]] = [:]
        var reported = Set<String>()
        for node in nodes where !isQualifierSegment(node) {
            let name = node.text
            guard !reported.contains(name) else { continue }
            if providers[name] == nil {
                providers[name] = await classes(named: name, imports: imports, index: context.index)
            }
            guard let found = providers[name], found.count > 1, await !isShadowed(name, at: node, context: context) else {
                continue
            }
            reported.insert(name)
            report(JavaInspectionSupport.inspection(
                rule,
                message: "Reference to '\(name)' is ambiguous, both \(found.map { "'\($0)'" }.joined(separator: " and ")) match; qualify it or add a single-type import",
                node: node
            ))
        }
    }

    private static func classes(named name: String, imports: [JavaImportEntry], index: JavaIndex) async -> [String] {
        var result: [String] = []
        for entry in imports {
            let candidate = "\(entry.qualifiedName).\(name)"
            if await index.classStub(qualifiedName: candidate) != nil, !result.contains(candidate) {
                result.append(candidate)
            }
        }
        return result
    }

    /// Whether something that shadows on-demand imports declares the name here: a type parameter, a member or local
    /// type, a single-type import or the file's package. The resolver leaves a real ambiguity unresolved.
    private static func isShadowed(_ name: String, at node: SyntaxNode, context: JavaInspectionContext) async -> Bool {
        if context.file.classes.contains(where: { $0.simpleName == name }) {
            return true
        }
        let resolution = JavaCompletionProvider.resolutionContext(
            in: context.tree, fileStubs: context.file, atByteOffset: node.startByte
        )
        let resolved = await JavaTypeResolver.resolve(
            .unresolved(simpleName: name, arguments: []), context: resolution, index: context.index
        )
        if case .unresolved = resolved {
            return false
        }
        return true
    }

    /// Whether `node` sits on the scope (left-hand) side of a qualified name: the scope is
    /// always followed by `.name`, so a scope segment ends strictly before the outermost
    /// qualified name does, while the trailing segment ends exactly where it does.
    private static func isQualifierSegment(_ node: SyntaxNode) -> Bool {
        var top = node
        while let parent = top.parent, parent.type == "scoped_type_identifier" {
            top = parent
        }
        return top.byteRange.upperBound > node.byteRange.upperBound
    }
}
