import EditorIntelligence
import Foundation
import JavaIntelligence
import Observation

/// What the Problems tab lists: diagnostics from the active editors (duplicate symbols, LSP…) and
/// from the Java compiler, merged per file. The grouping and sorting itself is
/// `DiagnosticGrouping`, so this stays a thin observable holder.
@MainActor
@Observable
final class IDEProblemsStore {
    /// Source name the Java compiler reports under; its diagnostics are kept apart from the
    /// editor's so a compile result is never listed twice.
    static let compilerSource = "javac"
    static let inspectionSource = "java-inspection"

    /// Every diagnostic bucket, keyed by source (`editor`, `javac`, `java-inspection`, `gradle`,
    /// `swiftpm`, …). An editor report rewrites only that file's `javac` entry. A build source
    /// never replaces another source.
    private var bySource: [String: [URL: [Diagnostic]]] = [:]
    private var staleByFile: [URL: Set<String>] = [:]
    private var reportedFiles: Set<URL> = []

    /// How many problems one file has, every source counted and duplicates dropped, whatever the severity filter.
    struct Counts: Equatable, Sendable {
        var errors = 0
        var warnings = 0
        /// Information and hints.
        var weaker = 0
    }

    /// Kept as diagnostics land and written only when a number moves, so the views that show totals
    /// (status bar, tab strip, inspection widget) neither regroup the project nor redraw on every report.
    private var countsByFile: [URL: Counts] = [:]
    /// Errors and warnings only: nothing shows a project-wide count of the weaker ones.
    private var totals = Counts()
    /// How many editor reports have landed per file, and what that count was when the agent last
    /// changed the file: a later count means the editor has analysed the agent's text.
    /// Not observed: every report bumps it and no view shows it.
    @ObservationIgnored private var editorReportCounts: [URL: Int] = [:]
    @ObservationIgnored private var agentEditBaselines: [URL: Int] = [:]
    private static let editorSource = "editor"

    var editorDiagnostics: [URL: [Diagnostic]] { bySource[Self.editorSource] ?? [:] }
    var compilerDiagnostics: [URL: [Diagnostic]] { bySource[Self.compilerSource] ?? [:] }
    var inspectionDiagnostics: [URL: [Diagnostic]] { bySource[Self.inspectionSource] ?? [:] }
    /// Build-system sources `setBuildDiagnostics(_:source:)` is called with. Each project system
    /// owns its own bucket, so a SwiftPM build never replaces Gradle's results or the reverse.
    static let gradleBuildSource = "gradle"
    static let mavenBuildSource = "maven"
    static let swiftPMBuildSource = "swiftpm"
    static let swiftPMDependencySource = "swiftpm-dependencies"
    static let xcodeBuildSource = "xcode"
    /// The builds a SwiftUI preview runs: their own bucket, so a preview never replaces a package build's problems.
    static let swiftUIPreviewBuildSource = "swiftui-preview"

    /// Every source's build problems, merged per file (sources in name order, so it is stable).
    /// Editor, javac and inspection buckets are not build output.
    var buildDiagnostics: [URL: [Diagnostic]] {
        var merged: [URL: [Diagnostic]] = [:]
        for source in bySource.keys.sorted() where !Self.isLanguageSource(source) {
            for (url, diagnostics) in bySource[source] ?? [:] {
                merged[url, default: []].append(contentsOf: diagnostics)
            }
        }
        return merged
    }

    private static func isLanguageSource(_ source: String) -> Bool {
        source == editorSource || source == compilerSource || source == inspectionSource
    }

    /// Project-level messages from the last Gradle run (failed tasks, dependency errors, test summary).
    private(set) var buildMessages: [GradleProblem] = []
    /// Called when the user opens a test-failure summary from the Problems list.
    var onShowTestResults: (() -> Void)?

    var visibleSeverities: Set<DiagnosticSeverity> = [.error, .warning, .information, .hint]

    /// Per open Java file: whether its missing-class checks ran (see `IDEResolutionStatus`).
    private(set) var resolutionStatus: [URL: IDEResolutionStatus] = [:]

    func setResolutionStatus(_ status: IDEResolutionStatus, for url: URL) {
        let key = url.standardizedFileURL
        guard resolutionStatus[key] != status else { return }
        resolutionStatus[key] = status
    }

    /// The panel's one note: anything unavailable, else anything pending, else nothing.
    var resolutionSummary: IDEResolutionStatus { IDEResolutionStatus.summary(resolutionStatus.values) }

    /// Files to list, after the severity filter.
    var files: [ProblemFile] {
        DiagnosticGrouping.files(
            from: [editorDiagnostics, compilerDiagnostics, inspectionDiagnostics, buildDiagnostics],
            severities: visibleSeverities
        )
    }

    /// Error, warning and weaker (information, hint) counts of one file across every source, ignoring
    /// the severity filter: what the editor's inspection widget shows.
    func counts(for url: URL) -> Counts {
        countsByFile[url.standardizedFileURL] ?? Counts()
    }

    /// Error and warning totals over every file, plus the build's own messages.
    var errorCount: Int { totals.errors + buildMessages.count { $0.severity == .error } }
    var warningCount: Int { totals.warnings + buildMessages.count { $0.severity == .warning } }
    var isEmpty: Bool { bySource.isEmpty && staleByFile.isEmpty && buildMessages.isEmpty }

    var visibleBuildMessages: [GradleProblem] {
        buildMessages.filter { message in
            switch message.severity {
            case .error: visibleSeverities.contains(.error)
            case .warning: visibleSeverities.contains(.warning)
            case .info: visibleSeverities.contains(.information)
            }
        }
    }

    func setBuildMessages(_ messages: [GradleProblem]) {
        buildMessages = messages
    }

    /// Takes an active editor's report. Compiler results in it are the service's cached ones for
    /// that file (which is how a re-opened file gets its problems back); the rest are the editor's.
    /// Inspection diagnostics in the same report are left in their own bucket.
    /// An empty report still counts as a report: the file was analysed and is clean, which
    /// the widget must tell apart from "no report yet".
    func setEditorDiagnostics(_ diagnostics: [Diagnostic], for url: URL) {
        let key = url.standardizedFileURL
        let own = diagnostics.filter { $0.source != Self.compilerSource && $0.source != Self.inspectionSource }
        replace(own, for: key, source: Self.editorSource)
        replace(diagnostics.filter { $0.source == Self.compilerSource }, for: key, source: Self.compilerSource)
        if !reportedFiles.contains(key) { reportedFiles.insert(key) }
        editorReportCounts[key, default: 0] += 1
    }

    /// The agent is about to change this file: remember how many reports it has had.
    func noteAgentEdit(of url: URL) {
        let key = url.standardizedFileURL
        agentEditBaselines[key] = editorReportCounts[key, default: 0]
    }

    /// Whether the editor has reported on the file since the agent last changed it. A file the agent
    /// never changed counts as reported.
    func hasEditorReportSinceAgentEdit(for url: URL) -> Bool {
        let key = url.standardizedFileURL
        guard let baseline = agentEditBaselines[key] else { return true }
        return editorReportCounts[key, default: 0] > baseline
    }

    /// The errors the editor lists for one file right now, from its own analysis, the compiler results
    /// it holds and the inspections, in line order. A source whose rows belong to older text is left
    /// out, and so is build output (it describes the last build, not this text).
    func currentErrors(for url: URL) -> [Diagnostic] {
        let key = url.standardizedFileURL
        let stale = staleByFile[key] ?? []
        var errors: [Diagnostic] = []
        for bucket in [Self.editorSource, Self.compilerSource, Self.inspectionSource] {
            // `staleSources` names diagnostic sources (what a provider reports under), not buckets.
            errors += (bySource[bucket]?[key] ?? []).filter { $0.severity == .error && !stale.contains($0.source) }
        }
        return errors.sorted { $0.range.start.line < $1.range.start.line }
    }

    /// Whether an editor report has landed for the file, even an empty one. Service
    /// publications alone don't count: only the editor refresh says the file's current
    /// text has been analysed.
    func hasEditorReport(for url: URL) -> Bool {
        reportedFiles.contains(url.standardizedFileURL)
    }

    func clearEditorDiagnostics(for url: URL) {
        replace([], for: url.standardizedFileURL, source: Self.editorSource)
        setStaleSources([], for: url)
        reportedFiles.remove(url.standardizedFileURL)
    }

    func setCompilerDiagnostics(_ diagnostics: [Diagnostic], for url: URL) {
        replace(diagnostics, for: url.standardizedFileURL, source: Self.compilerSource)
    }

    func setInspectionDiagnostics(_ diagnostics: [Diagnostic], for url: URL) {
        replace(diagnostics, for: url.standardizedFileURL, source: Self.inspectionSource)
    }

    /// Sources whose listed rows belong to older text, per file: the provider had no fresh
    /// result when the report landed, so the panel shows the previous text's rows as pending
    /// instead of treating them as current. A file with only stale flags and no diagnostics
    /// still counts as non-empty; badge counts use diagnostics only, so pending rows never
    /// inflate them. An empty set clears the file's flags.
    func setStaleSources(_ sources: Set<String>, for url: URL) {
        let key = url.standardizedFileURL
        guard staleByFile[key] ?? [] != sources else {
            return
        }
        staleByFile[key] = sources.isEmpty ? nil : sources
    }

    func staleSources(for url: URL) -> Set<String> {
        staleByFile[url.standardizedFileURL] ?? []
    }

    /// One source's diagnostics for one file. An empty list clears that source for the file.
    func publish(_ publication: DiagnosticPublication) {
        replace(publication.diagnostics, for: publication.url.standardizedFileURL, source: publication.source.rawValue)
    }

    /// Replaces `source`'s listed build problems with the ones from the run that just finished.
    /// Other sources' problems stay.
    func setBuildDiagnostics(_ diagnostics: [URL: [Diagnostic]], source: String) {
        var bucket: [URL: [Diagnostic]] = [:]
        for (url, list) in diagnostics where !list.isEmpty {
            bucket[url.standardizedFileURL, default: []].append(contentsOf: list)
        }
        let touched = Set(bucket.keys).union((bySource[source] ?? [:]).keys)
        guard !touched.isEmpty else {
            return
        }
        bySource[source] = bucket.isEmpty ? nil : bucket
        updateCounts(of: touched)
    }

    /// Drops a file's build problems from every build source, or all build sources with no URL.
    /// Editor, javac and inspection buckets stay.
    func clearBuildDiagnostics(for url: URL? = nil) {
        if let url {
            let key = url.standardizedFileURL
            for source in Array(bySource.keys) where !Self.isLanguageSource(source) {
                replace([], for: key, source: source)
            }
        } else {
            for source in Array(bySource.keys) where !Self.isLanguageSource(source) {
                removeSource(source)
            }
            buildMessages = []
        }
    }

    func clearCompilerDiagnostics() {
        removeSource(Self.compilerSource)
    }

    private func removeSource(_ source: String) {
        guard let bucket = bySource[source] else {
            return
        }
        bySource[source] = nil
        updateCounts(of: bucket.keys)
    }

    private func replace(_ diagnostics: [Diagnostic], for key: URL, source: String) {
        // Every pause in typing reports again, mostly the same rows under new ids: leave those alone.
        guard !Self.sameRows(bySource[source]?[key] ?? [], diagnostics) else {
            return
        }
        var bucket = bySource[source] ?? [:]
        bucket[key] = diagnostics.isEmpty ? nil : diagnostics
        bySource[source] = bucket.isEmpty ? nil : bucket
        updateCounts(of: [key])
    }

    /// Equal in everything but `id`, which a provider makes afresh on every run.
    private static func sameRows(_ lhs: [Diagnostic], _ rhs: [Diagnostic]) -> Bool {
        lhs.elementsEqual(rhs) { old, new in
            old.range == new.range && old.severity == new.severity && old.message == new.message
                && old.source == new.source && old.code == new.code
        }
    }

    private func updateCounts(of files: some Sequence<URL>) {
        var byFile = countsByFile
        var sum = totals
        for file in files {
            let old = byFile[file] ?? Counts()
            var new = Counts()
            // The panel's own grouping, so a badge never disagrees with the list about duplicates.
            let sets = bySource.values.compactMap { bucket in bucket[file].map { [file: $0] } }
            for row in DiagnosticGrouping.files(from: sets).flatMap(\.rows) {
                switch row.diagnostic.severity {
                case .error:
                    new.errors += 1
                case .warning:
                    new.warnings += 1
                case .information, .hint:
                    new.weaker += 1
                }
            }
            byFile[file] = new == Counts() ? nil : new
            sum.errors += new.errors - old.errors
            sum.warnings += new.warnings - old.warnings
        }
        if byFile != countsByFile { countsByFile = byFile }
        if sum != totals { totals = sum }
    }

    func toggleSeverity(_ severity: DiagnosticSeverity) {
        if visibleSeverities.contains(severity) {
            visibleSeverities.remove(severity)
        } else {
            visibleSeverities.insert(severity)
        }
    }
}
