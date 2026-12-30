import EditorIntelligence
import Foundation
import LanguageSyntax

/// Tree-sitter syntax errors for Java, plus the composite that pairs them with `javac`.
///
/// `JavaInspectionContext` declines a broken tree, so without this a Java file gets no squiggle
/// until `javac` runs — and `javac` only runs once Umbra has configured it. The syntax provider
/// reuses the inspection pass's incremental tree, so there is no second parse.
enum JavaSyntaxDiagnostics {
    /// A `java-syntax` provider over the shared parse cache, with token names in javac's
    /// spelling (`identifier` → `<identifier>`).
    static func provider(cache: JavaDocumentParseCache) -> SyntaxDiagnosticProvider {
        SyntaxDiagnosticProvider(
            name: "java-syntax",
            languageIdentifiers: ["java"],
            severity: .error,
            tokenName: SyntaxProblem.javacTokenName,
            adjustProblem: JavaMissingSemicolon.adjust
        ) { document in
            // A file with a URL reuses the inspection pass's incremental tree. A buffer without
            // one shares the parse of that text with every other feature asking for it.
            if document.url != nil { return await cache.tree(for: document) }
            guard !document.contentSnapshot.isElided else { return nil }
            return JavaParseMemo.shared.tree(for: document.text)
        }
    }
}

/// Drops the `javac` parser errors that restate a tree-sitter syntax problem, so one missing
/// `;` shows one squiggle and one Problems row instead of two. `javac`'s other errors
/// (say `cannot find symbol`) are kept, as are parser errors on lines without a syntax problem.
enum JavaParserErrorOverlap {
    /// The lines a syntax problem covers, by the start lines of its ranges.
    static func filter(javac: [Diagnostic], syntax: [Diagnostic]) -> [Diagnostic] {
        guard !syntax.isEmpty else { return javac }
        let lines = Set(syntax.map(\.range.start.line))
        return javac.filter { diagnostic in
            guard isParserError(diagnostic.message) else { return true }
            return !lines.contains(diagnostic.range.start.line)
        }
    }

    static func isParserError(_ message: String) -> Bool {
        if message.hasSuffix("expected") { return true }
        for prefix in [
            "illegal start of",
            "reached end of file while parsing",
            "not a statement",
            "unclosed",
            "'else' without 'if'",
            "orphaned",
        ] where message.hasPrefix(prefix) { return true }
        return false
    }
}

/// Drops the inspection findings that restate a fresh keyed `javac` error, so one typo shows
/// one squiggle and one Problems row instead of two. Only diagnostics with a `javac:<key>`
/// code (the warm server path) can suppress: cold CLI diagnostics carry no key, so meaning is
/// unknown and they suppress nothing. Stale compiler results suppress nothing either.
public enum JavaDiagnosticsMerger {
    /// The `javac` key groups each inspection rule restates; empty means no compiler twin.
    /// An import can fail as a missing symbol, a missing package, or an access violation.
    public static func errorGroups(forInspection code: String?) -> [String] {
        switch code {
        case "unresolved-member", "unresolved-type":
            return ["compiler.err.cant.resolve"]
        case "unresolved-import":
            return [
                "compiler.err.cant.resolve", "compiler.err.doesnt.exist",
                "compiler.err.not.def.public.cant.access", "compiler.err.report.access",
                "compiler.err.not.def.access.package.cant.access", "compiler.err.package.not.visible",
            ]
        case "ambiguous-import":
            return ["compiler.err.ref.ambiguous"]
        case "unreachable-code":
            return ["compiler.err.unreachable.stmt"]
        case "missing-return-statement":
            return ["compiler.err.missing.ret.stmt"]
        case "unimplemented-abstract-method":
            return ["compiler.err.does.not.override.abstract"]
        default:
            return []
        }
    }

    /// Whether an inspection finding restates a compile error (a compiler-shaped rule). When
    /// `javac` attributed the file, these are `javac`'s job even when it reported nothing.
    public static func isCompileFinding(_ code: String?) -> Bool {
        !errorGroups(forInspection: code).isEmpty
    }

    /// Keeps the findings the native engine still owns. With a fresh attributed `javac` result
    /// compile-shaped rules are dropped outright (javac owns compile errors, and a clean result
    /// removes stale native errors); when `javac` did not attribute the file, or the result is
    /// stale, native findings fill in and every finding stays.
    public static func filter(
        inspections: [Diagnostic], javac: [Diagnostic], fresh: Bool, analyzed: Bool = true
    ) -> [Diagnostic] {
        guard fresh, analyzed else { return inspections }
        return inspections.filter { !isCompileFinding($0.code) }
    }
}

/// The first diagnostics provider Java contributes: tree-sitter syntax errors, the `javac`
/// errors that say something new, and the inspection findings that say something newer still.
/// Built inside `JavaLanguageService`, which passes the inspection service in and lists no
/// separate inspections entry (one row per problem, not two).
public struct JavaSyntaxAwareDiagnostics: DiagnosticProvider {
    public nonisolated let name = "java-diagnostics"

    private let syntax: SyntaxDiagnosticProvider
    private let compiler: JavaCompilerDiagnosticsService
    private let inspections: JavaInspectionService?

    public init(
        syntax: SyntaxDiagnosticProvider,
        compiler: JavaCompilerDiagnosticsService,
        inspections: JavaInspectionService? = nil
    ) {
        self.syntax = syntax
        self.compiler = compiler
        self.inspections = inspections
    }

    public func diagnostics(for document: Document) async -> [Diagnostic] {
        guard !document.isDependencySource else { return [] }
        async let syntaxDiagnostics = syntax.diagnostics(for: document)
        async let compilerSnapshot = compiler.snapshot(for: document)
        guard let inspections else {
            let (syntaxResult, snapshot) = await (syntaxDiagnostics, compilerSnapshot)
            return merge(syntax: syntaxResult, compiler: snapshot, inspections: [])
        }
        async let inspectionDiagnostics = inspections.diagnostics(for: document)
        let (syntaxResult, snapshot, inspectionResult) = await (
            syntaxDiagnostics, compilerSnapshot, inspectionDiagnostics)
        return merge(syntax: syntaxResult, compiler: snapshot, inspections: inspectionResult)
    }

    /// The design diagram: a fresh attributed `javac` result owns compile errors, so its rows and
    /// native warnings stay while native compile-shaped findings go; otherwise native findings fill
    /// in for the compiler.
    private func merge(
        syntax: [Diagnostic], compiler snapshot: JavaCompilerDiagnosticsService.JavaCompileSnapshot,
        inspections: [Diagnostic]
    ) -> [Diagnostic] {
        let filteredCompiler = JavaParserErrorOverlap.filter(javac: snapshot.diagnostics, syntax: syntax)
        let ownsCompileErrors = snapshot.covers && snapshot.isFresh && snapshot.analyzed
        let native = inspections
        let keptNative = JavaDiagnosticsMerger.filter(
            inspections: native, javac: filteredCompiler, fresh: snapshot.isFresh, analyzed: snapshot.analyzed
        )
        if ownsCompileErrors {
            // `javac` attributed the file, so its compile errors replace both the parser's and the
            // native compiler-shaped findings. Native warnings remain.
            return filteredCompiler + keptNative
        }
        return syntax + filteredCompiler + keptNative
    }

    /// Freshness the editor actually sees. The tiered provider unions per-provider stale
    /// sets, and this struct is Java's only diagnostics provider, so without this override
    /// the services' own overrides never fire and nothing is ever stale. The compiler only
    /// marks `javac` when it covers the file: an unconfigured compiler never lands a result,
    /// so its staleness would be a permanent lie.
    public func diagnosticsWithFreshness(for document: Document) async -> (diagnostics: [Diagnostic], staleSources: Set<String>) {
        guard !document.isDependencySource else { return ([], []) }
        let diagnostics = await diagnostics(for: document)
        var stale: Set<String> = []
        if await compiler.covers(document), await !compiler.isFresh(document) { stale.insert("javac") }
        if let inspections, await !inspections.isFresh(document) { stale.insert("java-inspection") }
        return (diagnostics, stale)
    }
}
