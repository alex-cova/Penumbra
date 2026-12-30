import EditorIntelligence
import Foundation

/// The window as `IDEDiagnosticsController` sees it: the editors and the language services. Window
/// glue only; where results go is in `Intelligence/IDEDiagnosticsController.swift`.
extension IDEWorkspace: IDEDiagnosticsHost {
    var serviceDocuments: [EditorIntelligence.Document] { adapter?.openDocuments ?? [] }

    func editorDocumentURL(inPane paneID: UUID) -> URL? {
        guard let host = editorHosts.peek(paneID) else { return nil }
        return host.textView.documentURL ?? workbench.layout.findPane(id: paneID)?.selectedDocument?.url
    }

    func refreshDiagnostics(inPane paneID: UUID) {
        host(for: paneID).intelligenceController?.refreshDiagnostics()
    }

    func resolutionStatus(for url: URL) async -> IDEResolutionStatus {
        await javaSupport.resolutionStatus(for: url)
    }

    func isInspectionResultFresh(_ document: EditorIntelligence.Document) async -> Bool {
        await javaSupport.inspectionService.isFresh(document)
    }

    func isCompilerResultFresh(_ document: EditorIntelligence.Document) async -> Bool {
        await javaSupport.compilerDiagnostics.isFresh(document)
    }

    func compilerOwnsErrors(for url: URL) async -> Bool {
        guard let document = serviceDocuments.first(where: {
            $0.languageIdentifier == "java" && $0.url?.standardizedFileURL == url.standardizedFileURL
        }) else { return false }
        return await javaSupport.compilerDiagnostics.ownsCompileErrors(for: document)
    }

    func publishBuildDiagnostics(texts: [URL: String], diagnostics: [URL: [Diagnostic]], source: String) async {
        await javaSupport.buildDiagnostics.publish(texts: texts, diagnostics: diagnostics, source: source)
    }

    func clearPublishedBuildDiagnostics() async {
        await javaSupport.buildDiagnostics.clearAll()
    }

    func compileNow(_ documents: [EditorIntelligence.Document]) {
        javaSupport.compileNow(documents)
    }

    func restartSwiftIndexInspections(_ documents: [EditorIntelligence.Document]) {
        swiftSupport.inspections.clearIndexFindings()
        guard !documents.isEmpty else { return }
        swiftSupport.runIndexInspections(documents)
    }

    /// `IDEJavaRunHost`: a build's problems.
    func noteBuildDiagnostics(_ diagnostics: [URL: [Diagnostic]], source: String, texts: [URL: String]) {
        self.diagnostics.noteBuildDiagnostics(diagnostics, source: source, texts: texts)
    }
}
