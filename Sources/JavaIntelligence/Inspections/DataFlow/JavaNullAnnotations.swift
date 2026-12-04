import Foundation

/// What a nullness annotation on a declaration promises, read from the declaration's own modifiers. An annotation is a
/// contract the author wrote: unlike a guess from the code it holds across calls and for overriding methods, so the
/// flow analysis starts from it (a `@Nullable` parameter must be checked before it is dereferenced) and keeps it when
/// a call would otherwise make a field unknown.
///
/// Names only, never the package: `Nullable` from JetBrains, JSpecify, `javax.annotation`, Spring, Checker Framework
/// and AndroidX all mean the same here. `@NonNullApi` and `@NullMarked` (a default for a whole package or class) are not
/// read: they say nothing about one declaration.
/// Whether the flow analysis reads nullness annotations, the null-check contracts and same-file method effects.
/// `UMBRA_JAVA_FLOW_CONTRACTS=0` turns all three off, which is how a sweep compares what they add.
enum JavaFlowContracts {
    static let enabled = ProcessInfo.processInfo.environment["UMBRA_JAVA_FLOW_CONTRACTS"] != "0"
    /// Reading the bodies of the methods nothing can override when a source file is indexed, so another file's analysis can
    /// use the null they return (`JavaFlowFileFacts.inferredResultNullness`). `UMBRA_JAVA_FLOW_INFERENCE=0` turns it off
    /// without turning off the annotations; the index must be rebuilt for it to take effect.
    static let inferenceEnabled = enabled && ProcessInfo.processInfo.environment["UMBRA_JAVA_FLOW_INFERENCE"] != "0"
}

enum JavaNullAnnotations {
    /// The nullness a declaration's annotations promise, or nil when it has none (or both, which promises nothing).
    static func nullness(of declaration: SyntaxNode) -> JavaNullness? {
        guard JavaFlowContracts.enabled, let modifiers = declaration.firstNamedChild(ofType: "modifiers") else { return nil }
        // `@Nullable Foo[]`: a type-use annotation (JSpecify) before an array type is about the elements, a declaration
        // annotation (JetBrains, Spring 6) about the array, and the import is the only thing that tells them apart.
        // Neither is guessed at.
        if declaration.child(byFieldName: "type")?.type == "array_type" { return nil }
        var promises = Set<JavaNullness>()
        for annotation in modifiers.children where annotation.type == "marker_annotation" || annotation.type == "annotation" {
            guard let name = annotation.child(byFieldName: "name")?.text else { continue }
            let simple = String(name.split(separator: ".").last ?? Substring(name))
            switch JavaDeclaredNullness.forAnnotation(named: simple) {
            case .nullable?: promises.insert(.nullable)
            case .nonNull?: promises.insert(.nonNull)
            case .nullableIfNotOverridden?, nil: break   // never an annotation's promise
            }
        }
        return promises.count == 1 ? promises.first : nil
    }

    /// What a parameter promises: its own annotation, or, when it has none, the default of the nearest enclosing method or type
    /// that carries one (`@NullMarked`, `@NonNullApi`...) and then the package's. Primitives, arrays (a declaration annotation
    /// there is ambiguous) and type variables are never defaulted.
    static func parameterNullness(of parameter: SyntaxNode, packageDefault: JavaNullnessDefault?) -> JavaNullness? {
        if let explicit = nullness(of: parameter) { return explicit }
        guard JavaNullnessDefaults.enabled, parameter.type == "formal_parameter",
              !hasNullnessAnnotation(parameter),
              let typeNode = parameter.child(byFieldName: "type"),
              typeNode.type == "type_identifier" || typeNode.type == "generic_type" || typeNode.type == "scoped_type_identifier",
              parameter.child(byFieldName: "dimensions") == nil,
              parameter.firstNamedChild(ofType: "variable_declarator")?.child(byFieldName: "dimensions") == nil
        else { return nil }
        var variables = Set<String>()
        var effective: JavaNullnessDefault?
        var current = parameter.parent
        while let node = current {
            if let list = node.child(byFieldName: "type_parameters") {
                for item in list.namedChildren(ofType: "type_parameter") {
                    if let name = item.firstNamedChild(ofType: "type_identifier") { variables.insert(name.text) }
                }
            }
            if effective == nil, let marking = JavaNullDefaultSyntax.marking(ofDeclaration: node) { effective = marking }
            current = node.parent
        }
        if typeNode.type == "type_identifier", variables.contains(typeNode.text) { return nil }
        guard let rule = effective ?? packageDefault, rule.parameters else { return nil }
        return .nonNull
    }

    private static func hasNullnessAnnotation(_ declaration: SyntaxNode) -> Bool {
        JavaNullDefaultSyntax.annotationNames(in: declaration.firstNamedChild(ofType: "modifiers"))
            .contains { JavaDeclaredNullness.forAnnotation(named: $0) != nil }
    }

    /// What the annotations on a method declaration promise about its result, as a stub records it.
    static func declared(of declaration: SyntaxNode) -> JavaDeclaredNullness? {
        switch nullness(of: declaration) {
        case .nullable?: return .nullable
        case .nonNull?: return .nonNull
        default: return nil
        }
    }
}
