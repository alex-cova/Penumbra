import EditorIntelligence
import Foundation

/// The window as `IDEStructureController` sees it. Window glue only; the Structure tree and the
/// breadcrumbs are in `Panels/IDEStructureController.swift`.
extension IDEWorkspace: IDEStructureHost {
    var isStructureShowing: Bool { sidebar.showsStructureSidebar }

    var dedicatedStructureProvider: (any StructureProviding)? { languages.structure(for: statusLanguage) }

    var outlineProvider: any StructureProviding {
        dedicatedStructureProvider
            ?? SymbolStructureProvider(index: intelligenceServices.symbolIndex, parser: intelligenceServices.workbenchParser)
    }

    var editorDocument: EditorIntelligence.Document? { adapter.currentDocument }

    var sourceRootPaths: Set<String> { gradle.sourceRootPaths.union(maven.sourceRootPaths) }

    var projectTree: IDEFileNode? { project.rootNode }

    func projectNode(atPath path: String) -> IDEFileNode? {
        project.node(at: path)
    }

    func openBreadcrumbFile(_ url: URL) {
        Task { await openDocument(from: url) }
    }
}
