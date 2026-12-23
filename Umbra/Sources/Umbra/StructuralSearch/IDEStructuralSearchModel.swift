import Foundation
import JavaIntelligence
import Observation
import SwiftIntelligence

/// What the Search Structurally dialog asks and shows: the pattern, an optional replacement, what each variable of
/// the pattern may match, and where to look. Session-only, one per window; running a search needs the window's
/// project and editors, so that is in `IDEWorkspace+StructuralSearch.swift`.
@MainActor
@Observable
final class IDEStructuralSearchModel {
    enum Scope: String, CaseIterable, Identifiable {
        case project = "Project"
        case currentFile = "Current File"
        case openFiles = "Open Files"

        var id: String { rawValue }
    }

    enum Language: String, CaseIterable, Identifiable {
        case java = "Java"
        case swift = "Swift"

        var id: String { rawValue }
        var fileExtension: String { rawValue.lowercased() }
    }

    /// One variable of the pattern as the table shows it. Counts are text so a half-typed number is not lost.
    struct Row: Identifiable, Equatable {
        var name: String
        var minText = "1"
        /// Empty means no upper bound.
        var maxText = "1"
        var textPattern = ""
        var negates = false

        var id: String { name }

        var minCount: Int? { Int(minText.trimmingCharacters(in: .whitespaces)) }

        /// `nil` inside means unbounded; `nil` outside means the text is not a number.
        var maxCount: Int?? {
            let trimmed = maxText.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "∞" { return .some(nil) }
            guard let number = Int(trimmed) else { return nil }
            return .some(number)
        }

        var problem: String? {
            guard let minimum = minCount, minimum >= 0 else { return "$\(name)$: the minimum is a whole number, 0 or more." }
            guard let maximum = maxCount else { return "$\(name)$: the maximum is a whole number, or empty for no limit." }
            if let maximum, maximum < minimum { return "$\(name)$: the maximum is below the minimum." }
            if !textPattern.isEmpty, (try? NSRegularExpression(pattern: textPattern)) == nil {
                return "$\(name)$: the text is not a valid regular expression."
            }
            return nil
        }

        var swiftVariable: SwiftStructuralVariable? {
            variable.map {
                SwiftStructuralVariable(
                    name: $0.name, minCount: $0.minCount, maxCount: $0.maxCount, textPattern: $0.textPattern,
                    negatesTextPattern: $0.negatesTextPattern
                )
            }
        }

        var variable: JavaStructuralVariable? {
            guard let minimum = minCount, let maximum = maxCount else { return nil }
            return JavaStructuralVariable(
                name: name, minCount: minimum, maxCount: maximum, textPattern: textPattern.isEmpty ? nil : textPattern,
                negatesTextPattern: negates && !textPattern.isEmpty
            )
        }
    }

    struct Template: Identifiable {
        let title: String
        let pattern: String
        var replacement: String?
        /// Variables that take several items, as `(name, min, max)`; `nil` max is no limit.
        var counts: [(String, Int, Int?)] = []

        var id: String { title }
    }

    static let templates: [Template] = [
        Template(title: "Method calls with any arguments", pattern: "$obj$.$method$($args$)", counts: [("args", 0, nil)]),
        Template(title: "equals() → Objects.equals()", pattern: "$a$.equals($b$)", replacement: "java.util.Objects.equals($a$, $b$)"),
        Template(title: "Assignment to itself", pattern: "$x$ = $x$;"),
        Template(title: "Counting loops", pattern: "for (int $i$ = 0; $i$ < $n$; $i$++) {\n    $st$;\n}", counts: [("st", 0, nil)]),
        Template(title: "Private fields", pattern: "private $Type$ $field$;"),
        Template(title: "Classes that extend a class", pattern: "class $C$ extends $Base$ {}"),
        Template(title: "Uses of List<T>", pattern: "List<$T$>")
    ]

    static let swiftTemplates: [Template] = [
        Template(title: "Calls with any arguments", pattern: "$obj$.$method$($args$)", counts: [("args", 0, nil)]),
        Template(title: "count == 0 → isEmpty", pattern: "$x$.count == 0", replacement: "$x$.isEmpty"),
        Template(title: "Force unwraps", pattern: "$x$!"),
        Template(title: "Lock and unlock", pattern: "$lock$.lock()\n$body$\n$lock$.unlock()", counts: [("body", 0, nil)]),
        Template(title: "Published properties", pattern: "@Published var $name$: $Type$"),
        Template(title: "Classes with a base class or protocol", pattern: "class $C$: $Base$ {}"),
        Template(title: "Uses of an optional array", pattern: "[$T$]?")
    ]

    var templatesForLanguage: [Template] { language == .swift ? Self.swiftTemplates : Self.templates }

    var language = Language.java {
        didSet { if language != oldValue { refreshAnalysis() } }
    }
    var isPresented = false
    var isReplacing = false
    var scope = Scope.project
    var pattern = "" {
        didSet { if pattern != oldValue { refreshAnalysis() } }
    }
    var replacement = ""
    var rows: [Row] = []
    var status = ""
    private(set) var isRunning = false
    /// How the pattern reads ("expression", "statements"…), or nil while it does not.
    private(set) var kind: String?
    private(set) var patternProblem: String?
    @ObservationIgnored var task: Task<Void, Never>?

    private func refreshAnalysis() {
        guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            kind = nil
            patternProblem = nil
            rows = []
            return
        }
        do {
            let variables: [String]
            switch language {
            case .java:
                let info = try JavaStructuralSearch.analyze(pattern)
                (variables, kind) = (info.variables, info.kind)
            case .swift:
                let info = try SwiftStructuralSearch.analyze(pattern)
                (variables, kind) = (info.variables, info.kind)
            }
            patternProblem = nil
            let old = Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0) })
            rows = variables.map { old[$0] ?? Row(name: $0) }
        } catch {
            kind = nil
            patternProblem = error.localizedDescription
        }
    }

    var query: JavaStructuralQuery {
        JavaStructuralQuery(
            pattern: pattern, replacement: isReplacing ? replacement : nil, variables: rows.compactMap(\.variable)
        )
    }

    var swiftQuery: SwiftStructuralQuery {
        SwiftStructuralQuery(
            pattern: pattern, replacement: isReplacing ? replacement : nil, variables: rows.compactMap(\.swiftVariable)
        )
    }

    /// The first thing wrong with the constraints, nil when they are usable.
    var constraintProblem: String? { rows.lazy.compactMap(\.problem).first }

    /// Why the replacement cannot be used, nil when it can (or when nothing is being replaced).
    var replacementProblem: String? {
        guard isReplacing, patternProblem == nil, kind != nil else { return nil }
        if replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a replacement." }
        do {
            switch language {
            case .java: try JavaStructuralSearch.validateReplacement(of: query)
            case .swift: try SwiftStructuralSearch.validateReplacement(of: swiftQuery)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var problem: String? { patternProblem ?? constraintProblem ?? replacementProblem }

    var canSearch: Bool { kind != nil && patternProblem == nil && constraintProblem == nil && !isRunning }
    var canReplace: Bool { canSearch && isReplacing && replacementProblem == nil }

    func apply(_ template: Template) {
        pattern = template.pattern
        replacement = template.replacement ?? ""
        isReplacing = template.replacement != nil
        for (name, minimum, maximum) in template.counts {
            guard let index = rows.firstIndex(where: { $0.name == name }) else { continue }
            rows[index].minText = String(minimum)
            rows[index].maxText = maximum.map(String.init) ?? ""
        }
        status = ""
    }

    func begin(_ message: String) {
        isRunning = true
        status = message
    }

    func finish(_ message: String) {
        isRunning = false
        status = message
        task = nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        isRunning = false
    }
}
