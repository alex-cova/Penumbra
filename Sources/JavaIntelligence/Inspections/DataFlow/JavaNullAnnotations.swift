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
}

enum JavaNullAnnotations {
    private static let nullable: Set<String> = ["Nullable", "CheckForNull", "NullableDecl", "NullableType"]
    private static let nonNull: Set<String> = ["NonNull", "NotNull", "Nonnull", "NonNullDecl", "NonNullType"]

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
            if nullable.contains(simple) { promises.insert(.nullable) }
            if nonNull.contains(simple) { promises.insert(.nonNull) }
        }
        return promises.count == 1 ? promises.first : nil
    }
}
