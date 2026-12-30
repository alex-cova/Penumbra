import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import SwiftIntelligence

/// What diagnostics ask of the window: the open documents, the panes' editors and the language services.
@MainActor
protocol IDEDiagnosticsHost: AnyObject {
    /// Every document the language services hold.
    var serviceDocuments: [EditorIntelligence.Document] { get }
    /// The file the pane's editor shows; nil when the pane has no editor yet.
    func editorDocumentURL(inPane paneID: UUID) -> URL?
    /// The pane's editor asks for its diagnostics again.
    func refreshDiagnostics(inPane paneID: UUID)
    func resolutionStatus(for url: URL) async -> IDEResolutionStatus
    func isInspectionResultFresh(_ document: EditorIntelligence.Document) async -> Bool
    func isCompilerResultFresh(_ document: EditorIntelligence.Document) async -> Bool
    /// Whether a fresh attributed `javac` result owns compile errors for `url` right now.
    func compilerOwnsErrors(for url: URL) async -> Bool
    func publishBuildDiagnostics(texts: [URL: String], diagnostics: [URL: [Diagnostic]], source: String) async
    func clearPublishedBuildDiagnostics() async
    func compileNow(_ documents: [EditorIntelligence.Document])
    func restartSwiftIndexInspections(_ documents: [EditorIntelligence.Document])
}

/// Where compiler, build, inspection and language-server results go: the Problems panel, and the
/// squiggles of the editors showing those files.
@MainActor @Observable
final class IDEDiagnosticsController {
    weak var host: (any IDEDiagnosticsHost)?

    /// How long a burst of language-server pushes is collected before the panes are refreshed.
    @ObservationIgnored var refreshCoalesceInterval: Duration = .milliseconds(50)
    /// Called for each pane a push refreshed (tests).
    @ObservationIgnored var onPaneRefreshed: ((UUID) -> Void)?

    @ObservationIgnored private var pendingPaneIDs: Set<UUID> = []
    @ObservationIgnored private var coalesceTask: Task<Void, Never>?
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private let workbench: EditorWorkbench
    @ObservationIgnored private let problems: IDEProblemsStore
    /// The inspection service's unfiltered findings, kept so they can be republished when the
    /// compiler's ownership of compile errors changes.
    @ObservationIgnored private var rawInspectionDiagnostics: [URL: [Diagnostic]] = [:]
    /// Whether `javac` currently owns compile errors for a file (fresh and attributed).
    @ObservationIgnored private var compilerOwnsCompileErrors: [URL: Bool] = [:]

    init(workbench: EditorWorkbench, problems: IDEProblemsStore) {
        self.workbench = workbench
        self.problems = problems
    }

    func attach(host: any IDEDiagnosticsHost) {
        self.host = host
    }

    /// The window is closing: no pending or later push repaints anything.
    func stop() {
        isStopped = true
        coalesceTask?.cancel()
        coalesceTask = nil
        pendingPaneIDs.removeAll()
    }

    // MARK: - Language server pushes

    /// A language server pushed diagnostics for `uri`. Only panes showing that file are marked
    /// for refresh (compared by resolved file path so symlink spellings match), and bursts of
    /// pushes coalesce over `refreshCoalesceInterval` instead of cancelling and
    /// restarting every pane per message (SP-07).
    func refreshEditors(matching uri: String) {
        guard !uri.isEmpty, !isStopped else { return }
        let canonicalPath = Self.canonicalFilePath(from: uri)
        var matchedAny = false
        for pane in workbench.panes {
            guard pane.selectedDocument?.contentKind == .text,
                  let documentURL = host?.editorDocumentURL(inPane: pane.id) else { continue }
            if Self.paneDocument(documentURL, matchesURI: uri, canonicalPath: canonicalPath) {
                pendingPaneIDs.insert(pane.id)
                matchedAny = true
            }
        }
        guard matchedAny, coalesceTask == nil else { return }
        let delay = refreshCoalesceInterval
        coalesceTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, !self.isStopped else { return }
            self.coalesceTask = nil
            let paneIDs = self.pendingPaneIDs
            self.pendingPaneIDs.removeAll()
            for pane in self.workbench.panes where paneIDs.contains(pane.id) {
                guard self.host?.editorDocumentURL(inPane: pane.id) != nil else { continue }
                self.host?.refreshDiagnostics(inPane: pane.id)
                self.onPaneRefreshed?(pane.id)
            }
        }
    }

    /// Normalizes a file URI for matching across symlinked roots (`/var` vs `/private/var`)
    /// and percent-encoding differences.
    private static func canonicalFilePath(from uri: String) -> String? {
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func paneDocument(_ documentURL: URL, matchesURI uri: String, canonicalPath: String?) -> Bool {
        if let canonicalPath {
            return documentURL.standardizedFileURL.resolvingSymlinksInPath().path == canonicalPath
        }
        return documentURL.absoluteString == uri
    }

    // MARK: - Results

    /// The editor's own report for one of its documents.
    func applyEditorReport(_ report: DiagnosticReport) {
        guard let url = workbench.allDocuments().first(where: { $0.documentID == report.documentID })?.url else {
            return
        }
        problems.setEditorDiagnostics(report.diagnostics, for: url)
        problems.setStaleSources(report.staleSources, for: url)
    }

    func applyInspectionDiagnostics(_ diagnostics: [Diagnostic], for url: URL) {
        let key = url.standardizedFileURL
        rawInspectionDiagnostics[key] = diagnostics
        publishFilteredInspections(for: key, diagnostics: diagnostics)
        // An empty result is only "no problems" when the missing-class checks ran.
        Task { @MainActor [weak self] in
            guard let self, let status = await host?.resolutionStatus(for: url) else { return }
            problems.setResolutionStatus(status, for: url)
        }
        Task { @MainActor [weak self] in
            guard let self, let owns = await host?.compilerOwnsErrors(for: url) else { return }
            if compilerOwnsCompileErrors[key] != owns {
                compilerOwnsCompileErrors[key] = owns
                if let raw = rawInspectionDiagnostics[key] {
                    publishFilteredInspections(for: key, diagnostics: raw)
                }
            }
        }
        noteServiceResultFreshness(url: url, source: IDEProblemsStore.inspectionSource) { host, document in
            await host.isInspectionResultFresh(document)
        }
        refreshActivePane(showing: url)
    }

    /// A finished compile: list its problems, and redraw the squiggles if that file is showing.
    /// `analyzed` is whether `javac` attributed the file; when it did, it owns compile errors and
    /// the native compiler-shaped findings are hidden from Problems and the editor.
    func applyCompilerDiagnostics(_ diagnostics: [Diagnostic], for url: URL, analyzed: Bool = false) {
        let key = url.standardizedFileURL
        if compilerOwnsCompileErrors[key] != analyzed {
            compilerOwnsCompileErrors[key] = analyzed
            if let raw = rawInspectionDiagnostics[key] {
                publishFilteredInspections(for: key, diagnostics: raw)
            }
        }
        problems.publish(DiagnosticPublication(source: .javac, url: key, diagnostics: diagnostics))
        noteServiceResultFreshness(url: url, source: IDEProblemsStore.compilerSource) { host, document in
            await host.isCompilerResultFresh(document)
        }
        refreshActivePane(showing: url)
    }

    private func publishFilteredInspections(for url: URL, diagnostics: [Diagnostic]) {
        let owns = compilerOwnsCompileErrors[url] ?? false
        let kept = JavaDiagnosticsMerger.filter(
            inspections: diagnostics, javac: [], fresh: owns, analyzed: owns
        )
        problems.publish(DiagnosticPublication(source: .javaInspection, url: url, diagnostics: kept))
    }

    /// A build finished: list its problems and adopt them for the open editors, so a compile
    /// paints squiggles and the error stripe where the code is, not just rows in the Problems
    /// tab. Panes showing those files repaint once the rows are adopted.
    func noteBuildDiagnostics(_ diagnostics: [URL: [Diagnostic]], source: String, texts: [URL: String]) {
        problems.setBuildDiagnostics(diagnostics, source: source)
        Task { [weak self] in
            await self?.host?.publishBuildDiagnostics(texts: texts, diagnostics: diagnostics, source: source)
            let keys = Set(diagnostics.keys.map { $0.standardizedFileURL })
            self?.refreshPanes(showing: keys)
        }
    }

    /// An index pass finished for `url`: the editor's own report carries the `swift-inspection`
    /// rows, so refresh the panes showing the file (a save changes no text, so nothing would
    /// otherwise re-ask). The Swift twin of `applyInspectionDiagnostics`.
    func applySwiftInspectionDiagnostics(_ diagnostics: [Diagnostic], for url: URL) {
        refreshPanes(showing: [url.standardizedFileURL])
    }

    // MARK: - Settings and the compiler

    /// The Swift inspection options changed (they are read when an analysis runs), so each open editor
    /// asks for its diagnostics again. The stored index findings were computed under the old
    /// profile, so they go and every open Swift document gets a fresh pass.
    func swiftInspectionPreferencesChanged() {
        // Only Swift files carry these findings. With none open (the window's first apply, before
        // its session is restored) there is nothing to re-run or repaint, and the pass used to
        // build every pane's host to say so.
        let swiftDocuments = openSwiftDocuments()
        host?.restartSwiftIndexInspections(swiftDocuments)
        guard !swiftDocuments.isEmpty else { return }
        for pane in workbench.panes {
            host?.refreshDiagnostics(inPane: pane.id)
        }
    }

    /// The compiler was reconfigured: what the last build and compile said no longer holds.
    func compilerDidReconfigure() {
        problems.clearBuildDiagnostics()
        Task { [weak self] in await self?.host?.clearPublishedBuildDiagnostics() }
        host?.refreshDiagnostics(inPane: workbench.activePaneID)
        host?.compileNow(openJavaDocuments())
    }

    // MARK: - Open documents

    /// Open Java documents with the active one first, so a save reports on what the user is
    /// looking at before the rest.
    func openJavaDocuments() -> [EditorIntelligence.Document] {
        openDocuments(language: "java")
    }

    /// Open Swift documents with the active one first. A save runs the index-backed inspections
    /// for all of them (another file can change what is unused here), never on a keystroke.
    func openSwiftDocuments() -> [EditorIntelligence.Document] {
        openDocuments(language: SwiftAnalysis.languageIdentifier)
    }

    private func openDocuments(language: String) -> [EditorIntelligence.Document] {
        let activeURL = workbench.activePane.selectedDocument?.url?.standardizedFileURL
        let documents = host?.serviceDocuments.filter { $0.languageIdentifier == language && !$0.isDependencySource } ?? []
        return documents.sorted { lhs, _ in lhs.url?.standardizedFileURL == activeURL }
    }

    // MARK: - Panes

    private func refreshActivePane(showing url: URL) {
        if workbench.activePane.selectedDocument?.url?.standardizedFileURL == url.standardizedFileURL {
            host?.refreshDiagnostics(inPane: workbench.activePaneID)
        }
    }

    private func refreshPanes(showing urls: Set<URL>) {
        for pane in workbench.panes {
            guard let url = pane.selectedDocument?.url?.standardizedFileURL, urls.contains(url) else { continue }
            host?.refreshDiagnostics(inPane: pane.id)
        }
    }

    /// Records whether a just-published service result is already stale for the open file:
    /// a file edited mid-pass gets fresh diagnostics eventually, so the panel shows the
    /// published rows as pending rather than current. Only that source's flag moves; the
    /// other sources keep whatever the editor refresh last reported. A file that is not
    /// open leaves the flags alone.
    private func noteServiceResultFreshness(
        url: URL,
        source: String,
        isFresh: @escaping @MainActor (any IDEDiagnosticsHost, EditorIntelligence.Document) async -> Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, let host,
                  let document = openJavaDocuments().first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL })
            else { return }
            let fresh = await isFresh(host, document)
            var stale = problems.staleSources(for: url)
            if fresh {
                stale.remove(source)
            } else {
                stale.insert(source)
            }
            problems.setStaleSources(stale, for: url)
        }
    }
}
