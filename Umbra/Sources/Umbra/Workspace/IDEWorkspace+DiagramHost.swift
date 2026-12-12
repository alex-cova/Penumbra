import Foundation
import Penumbra
import SpringIntelligence

/// The window's side of `IDEDiagramController`: tab and viewer glue, and the language modules and
/// project systems that build their own diagrams.
extension IDEWorkspace: IDEDiagramHost {
    var activeSelectedDocument: WorkbenchDocument? {
        workbench.activePane.selectedDocument
    }

    func diagramTabs() -> [(documentID: UUID, paneID: UUID)] {
        workbench.panes.flatMap { pane in
            pane.documents.filter { $0.contentKind == .diagram }.map { (documentID: $0.id, paneID: pane.id) }
        }
    }

    func selectDiagramTab(_ documentID: UUID, in paneID: UUID) {
        selectTab(documentID, in: paneID)
    }

    func detachDiagramViewer(_ session: IDEDiagramSession, from pane: EditorPane) {
        editorHosts.peek(pane.id)?.diagramViewer.detach(session)
    }

    func loadModuleDiagram(_ request: IDEDiagramRequest, settings: IDEDiagramSettings) async -> IDEDiagramLoad? {
        for module in IDELanguageModules.all {
            if let loaded = await module.loadDiagram(request, settings: settings, workspace: self) {
                return loaded
            }
        }
        for system in projectSystems.systems {
            if let loaded = await system.loadDiagram(request, settings: settings, workspace: self) {
                return loaded
            }
        }
        return nil
    }

    func openSourceRange(_ url: URL, range: Range<Int>) {
        spring.openLocation(SpringSourceLocation(url: url, byteRange: range), title: url.lastPathComponent)
    }
}
