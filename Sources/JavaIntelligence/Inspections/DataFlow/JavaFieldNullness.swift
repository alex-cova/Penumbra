import Foundation

/// What the annotations on a field of another class promise about its value, for the reads the flow analysis could use,
/// resolved before the (synchronous) interpreter runs and kept beside the call verdicts on the tree's declaration cache,
/// keyed by the start of the field's name node. Run by the pipeline right after `JavaCallNullness.prepare`.
///
/// Two shapes are read: `receiver.name` (the receiver typed the way Go to Definition types it) and a bare `name` that
/// is neither a local nor a parameter and reaches an enclosing class through a supertype (an inherited field of a class
/// in another file or a library). A field the file itself declares is the interpreter's own business (`JavaFlowFileFacts`
/// tracks it, or deliberately does not), so a verdict is kept only when another class declares the field.
///
/// Only `@Nullable` is kept, for the reason `JavaCallNullness` gives. Only a name some stub promises is `@Nullable`
/// (`JavaNullnessNames.nullableFields`) is ever resolved.
enum JavaFieldNullness {
    static let maxResolutions = 250

    static func prepare(context: JavaInspectionContext) async {
        guard JavaFlowContracts.enabled else { return }
        let names = await context.index.nullnessNames()
        if names.shards.nullableFields.isEmpty && names.buffers.nullableFields.isEmpty { return }
        func promised(_ name: String) -> Bool { names.shards.nullableFields.contains(name) || names.buffers.nullableFields.contains(name) }
        /// An argument of a call that some stub gives a `@NonNull` parameter: what is passed matters to `nullable-argument`.
        let argumentMatters: (SyntaxNode) -> Bool = { outer in
            guard let name = outer.type == "method_invocation" ? outer.child(byFieldName: "name")?.text : JavaParameterNullness.creationSimpleName(outer) else { return false }
            return names.shards.nonNullParameters.contains(name) || names.buffers.nonNullParameters.contains(name)
        }

        // A field the file declares itself is the interpreter's own business, and for `this.f` or a bare `f` the file's
        // own declaration (or the local that hides it) is found before anything inherited.
        let declaredNames = Set(context.file.classes.flatMap { $0.fields.map(\.name) })
        var reads: [SyntaxNode] = []
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            switch node.type {
            case "field_access":
                if let field = node.child(byFieldName: "field"), promised(field.text), valueMatters(node, argumentMatters: argumentMatters) {
                    let object = node.child(byFieldName: "object")
                    let onThis = object?.type == "this"
                    if !(onThis && declaredNames.contains(field.text)) && (!onThis || mayInherit(node)) { reads.append(node) }
                }
            case "identifier":
                if promised(node.text), !declaredNames.contains(node.text), bareFieldPosition(node), valueMatters(node, argumentMatters: argumentMatters), mayInherit(node),
                   JavaDeclarationLocator.localDeclarationRange(name: node.text, in: context.tree, atByteOffset: node.startByte) == nil {
                    reads.append(node)
                }
            default:
                break
            }
            stack.append(contentsOf: node.namedChildren)
        }
        guard !reads.isEmpty else { return }
        reads.sort { $0.startByte < $1.startByte }

        let verdicts = await resolveAll(reads, context: context)
        if Task.isCancelled { return }
        context.tree.declarationCache.mergeCalleeNullness(verdicts)
    }

    private static func resolveAll(_ reads: [SyntaxNode], context: JavaInspectionContext) async -> [Int: JavaNullness] {
        var verdicts: [Int: JavaNullness] = [:]
        var seen: [String: Bool] = [:]
        var resolutions = 0
        for read in reads {
            if Task.isCancelled { break }
            let nameNode = read.type == "field_access" ? read.child(byFieldName: "field") : read
            guard let nameNode else { continue }
            // The same receiver text and name inside one method reach the same field: resolve it once.
            let key = "\(enclosingMemberStart(of: read))|\(read.type == "field_access" ? read.child(byFieldName: "object")?.text ?? "" : "")|\(nameNode.text)"
            if let known = seen[key] {
                if known { verdicts[nameNode.startByte] = .nullable }
                continue
            }
            guard resolutions < maxResolutions else { break }
            resolutions += 1
            let nullable = await isNullable(read, nameNode: nameNode, context: context)
            seen[key] = nullable
            if nullable { verdicts[nameNode.startByte] = .nullable }
        }
        return verdicts
    }

    private static func isNullable(_ read: SyntaxNode, nameNode: SyntaxNode, context: JavaInspectionContext) async -> Bool {
        let session = JavaInspectionSupport.session(for: context, at: read.startByte)
        // A bare name or `this.f` may reach a field the buffer's own class inherits, and that class is not in the index.
        // Making it visible switches off the shared member cache, so only those reads pay for it.
        let object = read.type == "field_access" ? read.child(byFieldName: "object") : nil
        if read.type == "identifier" || object?.type == "this" || object?.type == "super" {
            return await session.withBufferVisible(context: context) {
                await judge(read, nameNode: nameNode, session: session, context: context)
            }
        }
        return await judge(read, nameNode: nameNode, session: session, context: context)
    }

    private static func judge(_ read: SyntaxNode, nameNode: SyntaxNode, session: JavaNavigationSession, context: JavaInspectionContext) async -> Bool {
        if read.type == "field_access" {
            guard let target = await session.fieldAccessTarget(read), target.field.nullness == .nullable else { return false }
            return !declaredHere(target.declaringClass, context: context)
        }
        // A bare name: a local or parameter of that name shadows any field.
        if session.scopeDeclarationRange(named: nameNode.text, labels: false) != nil
            || JavaDeclarationLocator.localDeclarationRange(name: nameNode.text, in: context.tree, atByteOffset: read.startByte) != nil {
            return false
        }
        for supertype in await session.anonymousClassSupertypes(of: read) {
            if let target = await session.fieldTarget(named: nameNode.text, on: supertype, mode: .instance, qualifier: .simpleName) {
                return target.field.nullness == .nullable && !declaredHere(target.declaringClass, context: context)
            }
        }
        for enclosing in session.context.enclosingTypeQualifiedNames {
            let type = JavaTypeRef.classType(qualifiedName: enclosing, arguments: [], outer: nil)
            if let target = await session.fieldTarget(named: nameNode.text, on: type, mode: .instance) {
                return target.field.nullness == .nullable && !declaredHere(target.declaringClass, context: context)
            }
        }
        return false
    }

    /// A field of a class this file declares: the interpreter tracks it from the file's own declarations.
    private static func declaredHere(_ declaringClass: String, context: JavaInspectionContext) -> Bool {
        context.file.classes.contains { $0.qualifiedName == declaringClass }
    }

    /// Whether the value of the read is used in a way the analysis can follow: dereferenced, stored in a variable or
    /// assigned. A read handed to a call, returned, compared or assigned *to* is not worth a resolution.
    private static func valueMatters(_ read: SyntaxNode, argumentMatters: (SyntaxNode) -> Bool) -> Bool {
        var node = read
        while let parent = node.parent {
            switch parent.type {
            case "parenthesized_expression", "cast_expression":
                node = parent
            case "method_invocation", "field_access":
                return parent.child(byFieldName: "object")?.byteRange == node.byteRange
            case "array_access":
                return parent.child(byFieldName: "array")?.byteRange == node.byteRange
            case "variable_declarator":
                return parent.child(byFieldName: "value")?.byteRange == node.byteRange
            case "assignment_expression":
                return parent.child(byFieldName: "right")?.byteRange == node.byteRange
            case "argument_list":
                guard let outer = parent.parent else { return false }
                return argumentMatters(outer)
            default:
                return false
            }
        }
        return false
    }

    /// A bare identifier standing for a value: not the `field` of an access or the name of a declaration or a call.
    private static func bareFieldPosition(_ node: SyntaxNode) -> Bool {
        guard let parent = node.parent else { return false }
        switch parent.type {
        case "field_access": return parent.child(byFieldName: "object")?.byteRange == node.byteRange
        case "method_invocation": return parent.child(byFieldName: "object")?.byteRange == node.byteRange
        default: return true
        }
    }

    /// Whether a class around `node` has a supertype that could supply a field the file does not show: an `extends` or
    /// `implements` clause, or an anonymous class body.
    private static func mayInherit(_ node: SyntaxNode) -> Bool {
        var current = node.parent
        while let candidate = current {
            switch candidate.type {
            case "class_declaration", "enum_declaration", "record_declaration", "interface_declaration":
                if candidate.namedChildren.contains(where: { $0.type == "superclass" || $0.type == "super_interfaces" || $0.type == "extends_interfaces" }) {
                    return true
                }
            case "class_body":
                if candidate.parent?.type == "object_creation_expression" { return true }
            default:
                break
            }
            current = candidate.parent
        }
        return false
    }

    private static func enclosingMemberStart(of node: SyntaxNode) -> Int {
        var current = node.parent
        while let candidate = current {
            if candidate.type == "method_declaration" || candidate.type == "constructor_declaration" || candidate.type == "lambda_expression" {
                return candidate.startByte
            }
            current = candidate.parent
        }
        return -1
    }
}
