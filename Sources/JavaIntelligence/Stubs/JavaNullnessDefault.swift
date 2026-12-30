import Foundation

/// What an annotation on a package or a type says about every declaration inside it that carries no nullness annotation of its
/// own: `@NullMarked` (JSpecify) and `@NonNullApi` (Spring) make parameters and results non-null, `@ParametersAreNonnullByDefault`
/// only parameters, `@MethodsReturnNonnullByDefault` only results. `@NullUnmarked` switches a surrounding default off.
///
/// Fields are not covered: a field's verdict is only ever `@Nullable`, and a default says nothing in that direction.
public struct JavaNullnessDefault: Hashable, Sendable {
    public var parameters: Bool
    public var results: Bool

    public init(parameters: Bool = false, results: Bool = false) {
        self.parameters = parameters
        self.results = results
    }

    public static let unmarked = JavaNullnessDefault()
    public var isEmpty: Bool { !parameters && !results }

    /// What an annotation named `simpleName` sets, or nil for any other annotation. Names only, as for `@Nullable`.
    public static func forAnnotation(named simpleName: String) -> JavaNullnessDefault? {
        switch simpleName {
        case "NullMarked": return JavaNullnessDefault(parameters: true, results: true)
        case "NonNullApi": return JavaNullnessDefault(parameters: true, results: true)
        case "ParametersAreNonnullByDefault": return JavaNullnessDefault(parameters: true)
        case "MethodsReturnNonnullByDefault": return JavaNullnessDefault(results: true)
        case "NullUnmarked": return JavaNullnessDefault.unmarked
        default: return nil
        }
    }

    /// The combined default of several annotations on one element (`@ParametersAreNonnullByDefault` and
    /// `@MethodsReturnNonnullByDefault` together), nil when none is a default annotation. `@NullUnmarked` alone resets.
    public static func combining(_ names: [String]) -> JavaNullnessDefault? {
        var found = false
        var result = JavaNullnessDefault.unmarked
        for name in names {
            guard let one = forAnnotation(named: name) else { continue }
            found = true
            result.parameters = result.parameters || one.parameters
            result.results = result.results || one.results
        }
        return found ? result : nil
    }
}

/// Applies defaults to stubs after they are built, from source or from class files alike, so one rule serves both.
enum JavaNullnessDefaults {
    static var enabled: Bool { JavaFlowContracts.enabled && ProcessInfo.processInfo.environment["UMBRA_JAVA_NULL_DEFAULTS"] != "0" }

    /// `markings` is keyed by qualified name and holds only the types that carry a default annotation; `packageDefaults` by package.
    /// The nearest marking along the outer-type chain wins, then the package's.
    static func apply(
        to classes: [JavaClassStub], markings: [String: JavaNullnessDefault], packageDefaults: [String: JavaNullnessDefault]
    ) -> [JavaClassStub] {
        guard enabled, !(markings.isEmpty && packageDefaults.isEmpty) else { return classes }
        let byName = Dictionary(classes.map { ($0.qualifiedName, $0) }, uniquingKeysWith: { first, _ in first })
        return classes.map { stub in
            var effective: JavaNullnessDefault?
            var variables = Set<String>()
            var current: JavaClassStub? = stub
            var guardCount = 0
            while let type = current, guardCount < 32 {
                guardCount += 1
                variables.formUnion(type.typeParameters.map(\.name))
                if effective == nil { effective = markings[type.qualifiedName] }
                current = type.outerQualifiedName.flatMap { byName[$0] }
            }
            let applied = effective ?? packageDefaults[stub.packageName]
            guard let applied, !applied.isEmpty else { return stub }
            return stub.applyingNullnessDefault(applied, enclosingTypeVariables: variables)
        }
    }

    /// Whether a type is one a default can make non-null: a class type, not a primitive, an array (a declaration annotation
    /// there is ambiguous), a wildcard or a type variable.
    static func isDefaultable(_ type: JavaTypeRef, variables: Set<String>) -> Bool {
        switch type {
        case .classType: return true
        case .unresolved(let name, _): return !variables.contains(name)
        default: return false
        }
    }
}

extension JavaClassStub {
    func applyingNullnessDefault(_ rule: JavaNullnessDefault, enclosingTypeVariables: Set<String>) -> JavaClassStub {
        let rebuilt = methods.map { method -> JavaMethodStub in
            var variables = enclosingTypeVariables
            variables.formUnion(method.typeParameters.map(\.name))
            let parameters = method.parameters.map { parameter -> JavaParameterStub in
                guard rule.parameters, parameter.nullness == nil,
                      JavaNullnessDefaults.isDefaultable(parameter.type, variables: variables) else { return parameter }
                return JavaParameterStub(name: parameter.name, type: parameter.type, nullness: .nonNull)
            }
            var returnNullness = method.returnNullness
            if rule.results, returnNullness == nil, !method.isConstructor,
               JavaNullnessDefaults.isDefaultable(method.returnType, variables: variables) {
                returnNullness = .nonNull
            }
            if parameters == method.parameters, returnNullness == method.returnNullness { return method }
            return JavaMethodStub(
                name: method.name, typeParameters: method.typeParameters, parameters: parameters, returnType: method.returnType,
                thrownTypes: method.thrownTypes, modifiers: method.modifiers, isConstructor: method.isConstructor,
                javadoc: method.javadoc, returnNullness: returnNullness, contract: method.contract)
        }
        return JavaClassStub(
            binaryName: binaryName, qualifiedName: qualifiedName, simpleName: simpleName, packageName: packageName,
            outerQualifiedName: outerQualifiedName, kind: kind, modifiers: modifiers, typeParameters: typeParameters,
            superclass: superclass, interfaces: interfaces, fields: fields, methods: rebuilt, innerTypeNames: innerTypeNames,
            origin: origin, javadoc: javadoc)
    }
}

/// Reads defaults from syntax. Package defaults come from the annotations of a `package-info.java`'s package declaration.
enum JavaNullDefaultSyntax {
    /// The annotation simple names in a modifiers node (or any node whose annotation children are direct).
    static func annotationNames(in node: SyntaxNode?) -> [String] {
        guard let node else { return [] }
        return node.children.compactMap { child -> String? in
            guard child.type == "marker_annotation" || child.type == "annotation",
                  let name = child.child(byFieldName: "name")?.text else { return nil }
            return String(name.split(separator: ".").last ?? Substring(name))
        }
    }

    static func marking(ofDeclaration declaration: SyntaxNode) -> JavaNullnessDefault? {
        JavaNullnessDefault.combining(annotationNames(in: declaration.firstNamedChild(ofType: "modifiers")))
    }

    /// `package-info.java` text: the package it names and the default its annotations set.
    static func packageInfo(in tree: JavaSyntaxTree) -> (package: String, marking: JavaNullnessDefault)? {
        for node in tree.rootNode.namedChildren where node.type == "package_declaration" {
            guard let nameNode = node.namedChildren.first(where: { $0.type == "scoped_identifier" || $0.type == "identifier" }),
                  let marking = JavaNullnessDefault.combining(annotationNames(in: node)) else { return nil }
            return (JavaTypeNodeConverter.dottedName(nameNode), marking)
        }
        return nil
    }

    /// Defaults by qualified type name for the type declarations of a file (nested ones included).
    static func typeMarkings(in tree: JavaSyntaxTree, packageName: String) -> [String: JavaNullnessDefault] {
        var result: [String: JavaNullnessDefault] = [:]
        let types: Set<String> = ["class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"]
        func visit(_ node: SyntaxNode, outer: String?) {
            guard JavaStackSpace.hasRoom() else { return }
            guard types.contains(node.type), let name = node.child(byFieldName: "name")?.text else { return }
            let qualified = outer.map { "\($0).\(name)" } ?? (packageName.isEmpty ? name : "\(packageName).\(name)")
            if let marking = marking(ofDeclaration: node) { result[qualified] = marking }
            guard let body = node.child(byFieldName: "body") else { return }
            for member in body.namedChildren { visit(member, outer: qualified) }
            for constant in body.namedChildren where constant.type == "enum_body_declarations" {
                for member in constant.namedChildren { visit(member, outer: qualified) }
            }
        }
        for node in tree.rootNode.namedChildren { visit(node, outer: nil) }
        return result
    }
}

/// The default a sibling `package-info.java` sets for a file's package, for the paths that build a single file's stubs
/// (the open-buffer overlay and the inspections) and so cannot see the index's own pass over a source root.
enum JavaPackageNullness {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (stamp: Date, defaults: [String: JavaNullnessDefault])] = [:]

    static func defaults(forFileAt url: URL) -> [String: JavaNullnessDefault] {
        guard JavaNullnessDefaults.enabled, url.isFileURL, url.lastPathComponent != "package-info.java" else { return [:] }
        let info = url.deletingLastPathComponent().appendingPathComponent("package-info.java")
        guard let date = (try? FileManager.default.attributesOfItem(atPath: info.path))?[.modificationDate] as? Date else { return [:] }
        lock.lock()
        if let hit = cache[info.path], hit.stamp == date { lock.unlock(); return hit.defaults }
        lock.unlock()
        var found: [String: JavaNullnessDefault] = [:]
        if let text = try? String(contentsOf: info, encoding: .utf8), let tree = JavaSyntaxParser().parse(text),
           let parsed = JavaNullDefaultSyntax.packageInfo(in: tree) {
            found[parsed.package] = parsed.marking
        }
        lock.lock()
        if cache.count > 256 { cache.removeAll() }
        cache[info.path] = (date, found)
        lock.unlock()
        return found
    }
}
