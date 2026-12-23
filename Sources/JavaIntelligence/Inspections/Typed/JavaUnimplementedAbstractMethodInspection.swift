import EditorIntelligence
import Foundation

/// An abstract method a concrete type has to implement and does not.
struct JavaUnimplementedMethod: Hashable {
    let method: JavaMethodStub
    let declaringClass: String

    /// `apply(Widget)`: the name and the parameter types as written in the declaration.
    var displayName: String {
        "\(method.name)(\(method.parameters.map { JavaCompletionItemFactory.display($0.type) }.joined(separator: ", ")))"
    }

    var simpleOwner: String { String(declaringClass.split(separator: ".").last ?? Substring(declaringClass)) }
}

/// Which abstract methods a concrete type leaves unimplemented, from the member walk completion's "implement
/// methods" item uses (`JavaMemberLookup.members`: most-derived first, overrides folded in). `nil` means the answer
/// is unknown (a supertype the index lacks, a Lombok class), which callers treat as "report nothing".
enum JavaUnimplementedMembers {
    /// - Parameters:
    ///   - selfRef: the type being checked (a class, record or enum), or for an anonymous class or an enum constant
    ///     body the type it extends or implements.
    ///   - includesSelfMembers: false for a named type (an abstract method it declares itself is a different error),
    ///     true for an anonymous body, whose `selfRef` is its supertype.
    ///   - bodyMethods: `name/arity` keys of the methods the body declares, for an anonymous class that has no stub.
    static func missing(
        of selfRef: JavaTypeRef, includesSelfMembers: Bool, bodyMethods: Set<String>,
        context: JavaResolutionContext, index: JavaIndex
    ) async -> [JavaUnimplementedMethod]? {
        guard case .classType(let selfName, _, _) = selfRef,
              await JavaMemberLookup.closedHierarchy(of: selfName, context: context, index: index) != nil else { return nil }
        let members = await JavaMemberLookup.members(of: selfRef, mode: .instance, context: context, index: index)
        var kindCache: [String: JavaTypeKind?] = [:]
        var abstract: [JavaUnimplementedMethod] = []
        // `name/arity` of every method with a body somewhere in the hierarchy. The member walk folds overrides by
        // erased signature, which a generic implementation (`accept(String)` for `accept(T)`) does not always equal,
        // so a same-name, same-arity implementation counts as one: this rule would rather miss than invent.
        var implemented = bodyMethods
        // The compiler writes these for every record; `java.lang.Record` declares them abstract.
        if await index.classStub(qualifiedName: selfName)?.kind == .recordKind {
            implemented.formUnion(["equals/1", "hashCode/0", "toString/0"])
        }
        for member in members {
            guard case .method(let method, let declaringClass) = member, !method.isConstructor else { continue }
            let modifiers = method.modifiers
            guard !modifiers.contains(.staticFlag), !modifiers.contains(.privateFlag) else { continue }
            let kind: JavaTypeKind?
            if let cached = kindCache[declaringClass] {
                kind = cached
            } else {
                kind = await index.classStub(qualifiedName: declaringClass)?.kind
                kindCache[declaringClass] = kind
            }
            let isAbstract = modifiers.contains(.abstractFlag) || (kind == .interfaceKind && !modifiers.contains(.defaultMethod))
            let key = "\(method.name)/\(method.parameters.count)"
            if isAbstract {
                if declaringClass == selfName && !includesSelfMembers { continue }
                abstract.append(JavaUnimplementedMethod(method: method, declaringClass: declaringClass))
            } else {
                implemented.insert(key)
            }
        }
        var seen = Set<String>()
        return abstract.filter { candidate in
            let key = "\(candidate.method.name)/\(candidate.method.parameters.count)"
            guard !implemented.contains(key) else { return false }
            // The same abstract method reached through two interfaces is one obligation.
            return seen.insert(candidate.displayName).inserted
        }
    }
}

/// `class Impl implements Processor {}`: javac's `does.not.override.abstract`, for a concrete class, record, enum
/// constant body or anonymous class, with **every** missing method listed (javac names only the first).
///
/// Index-backed, so it needs a clean tree and a hierarchy the index knows completely (`closedHierarchy`): any
/// supertype the index lacks makes the answer unknown, and unknown reports nothing. Tests: `JavaUnimplementedAbstractMethodTests`.
enum JavaUnimplementedAbstractMethodInspection: JavaTypedInspection {
    static let rule = JavaInspectionRule.unimplementedAbstractMethod
    static let nodeTypes: Set<String> = ["class_declaration", "record_declaration", "enum_declaration", "enum_constant", "object_creation_expression"]
    private static let maxResolutions = 200

    static func check(nodes: [SyntaxNode], context: JavaInspectionContext, report: (JavaInspection) -> Void) async {
        var resolutions = 0
        for node in nodes {
            guard resolutions < maxResolutions, let target = target(of: node, context: context) else { continue }
            resolutions += 1
            let missing = await missingMethods(for: target, context: context)
            guard let missing, !missing.isEmpty else { continue }
            report(JavaInspectionSupport.inspection(
                rule, message: message(for: target.displayName, missing: missing), node: target.reportNode,
                fixTitle: "Implement methods"))
        }
    }

    /// The methods `target` leaves unimplemented; `nil` when the hierarchy is not fully known.
    static func missingMethods(for target: Target, context: JavaInspectionContext) async -> [JavaUnimplementedMethod]? {
        let session = JavaInspectionSupport.session(for: context, at: target.body.startByte + 1)
        guard let selfRef = await target.selfRef(session) else { return nil }
        // The buffer's own classes are not on disk in the state being checked: the member walk reads a source
        // class's declaring file for its imports, so hand it this buffer's text for this file.
        let path = context.url.standardizedFileURL.path
        let buffer = context.source
        return await session.withLiveStubs {
            await JavaMemberLookup.$sourceTextProvider.withValue({ @Sendable url in
                url.standardizedFileURL.path == path ? buffer : nil
            }) {
                await JavaUnimplementedMembers.missing(
                    of: selfRef, includesSelfMembers: target.includesSelfMembers, bodyMethods: target.bodyMethods,
                    context: session.context, index: session.index)
            }
        }
    }

    static func message(for name: String, missing: [JavaUnimplementedMethod]) -> String {
        if missing.count == 1, let only = missing.first {
            return "\(name) is not abstract and does not override abstract method \(only.displayName) in \(only.simpleOwner)"
        }
        let list = missing.prefix(4).map { "\($0.displayName) in \($0.simpleOwner)" }.joined(separator: ", ")
        let more = missing.count > 4 ? ", and \(missing.count - 4) more" : ""
        return "\(name) is not abstract and does not override \(missing.count) abstract methods: \(list)\(more)"
    }

    // MARK: - Targets

    /// What to check at one node: where its body is, what it extends, where to report.
    struct Target {
        let body: SyntaxNode
        let reportNode: SyntaxNode
        let displayName: String
        let includesSelfMembers: Bool
        let bodyMethods: Set<String>
        let selfRef: (JavaNavigationSession) async -> JavaTypeRef?
    }

    static func target(of node: SyntaxNode, context: JavaInspectionContext) -> Target? {
        switch node.type {
        case "class_declaration", "record_declaration":
            guard !node.hasModifier("abstract"), let name = node.child(byFieldName: "name"), let body = node.child(byFieldName: "body"),
                  let stub = namedStub(for: name, in: context) else { return nil }
            return Target(
                body: body, reportNode: name, displayName: stub.simpleName, includesSelfMembers: false, bodyMethods: [],
                selfRef: { _ in ownRef(of: stub) })
        case "enum_declaration":
            // Constants with bodies may each implement what the enum leaves abstract; judging the enum is a
            // different question, so only a plain enum is checked here.
            guard let name = node.child(byFieldName: "name"), let body = node.child(byFieldName: "body"),
                  !body.namedChildren.contains(where: { $0.type == "enum_constant" && $0.namedChildren.contains { $0.type == "class_body" } }),
                  let stub = namedStub(for: name, in: context) else { return nil }
            return Target(
                body: body, reportNode: name, displayName: stub.simpleName, includesSelfMembers: false, bodyMethods: [],
                selfRef: { _ in ownRef(of: stub) })
        case "enum_constant":
            guard let body = node.namedChildren.first(where: { $0.type == "class_body" }),
                  let enumNode = enclosing(node, "enum_declaration"), let enumName = enumNode.child(byFieldName: "name"),
                  let stub = namedStub(for: enumName, in: context), let constant = node.child(byFieldName: "name") else { return nil }
            return Target(
                body: body, reportNode: constant, displayName: "\(stub.simpleName).\(constant.text)", includesSelfMembers: true,
                bodyMethods: declaredMethods(in: body), selfRef: { _ in ownRef(of: stub) })
        case "object_creation_expression":
            guard let body = node.children.first(where: { $0.type == "class_body" }), let typeNode = node.child(byFieldName: "type") else { return nil }
            return Target(
                body: body, reportNode: typeNode, displayName: "Anonymous class derived from \(typeNode.text)", includesSelfMembers: true,
                bodyMethods: declaredMethods(in: body), selfRef: { session in await createdType(typeNode, at: node, session: session) })
        default:
            return nil
        }
    }

    private static func namedStub(for name: SyntaxNode, in context: JavaInspectionContext) -> JavaClassStub? {
        context.file.classes.first { stub in
            if case .source(_, let range) = stub.origin { return range == name.byteRange }
            return false
        }
    }

    /// The type with its own variables as arguments, so generic supertypes substitute through it.
    private static func ownRef(of stub: JavaClassStub) -> JavaTypeRef {
        .classType(
            qualifiedName: stub.qualifiedName,
            arguments: stub.typeParameters.map { .type(.typeVariable(name: $0.name)) },
            outer: nil)
    }

    private static func createdType(_ typeNode: SyntaxNode, at node: SyntaxNode, session: JavaNavigationSession) async -> JavaTypeRef? {
        let raw = JavaTypeNodeConverter.convert(typeNode)
        let resolved = await JavaTypeResolver.resolve(raw, context: session.context, index: session.index)
        guard case .classType(let name, let arguments, _) = resolved else { return nil }
        return .classType(qualifiedName: name, arguments: arguments, outer: nil)
    }

    private static func declaredMethods(in body: SyntaxNode) -> Set<String> {
        var keys = Set<String>()
        for member in body.namedChildren where member.type == "method_declaration" {
            guard let name = member.child(byFieldName: "name")?.text else { continue }
            keys.insert("\(name)/\(JavaTypeKeys.keys(of: member).count)")
        }
        return keys
    }

    private static func enclosing(_ node: SyntaxNode, _ type: String) -> SyntaxNode? {
        var current = node.parent
        while let candidate = current {
            if candidate.type == type { return candidate }
            current = candidate.parent
        }
        return nil
    }
}
