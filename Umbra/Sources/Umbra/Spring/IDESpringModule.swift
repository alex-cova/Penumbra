import EditorIntelligence
import Penumbra
import SwiftUI

/// Spring's contribution to the window: the Spring sidebar tab (offered only when a Spring module was detected), a few
/// commands, and the bean and context graphs. The semantic model itself lives in `SpringIntelligence`; this is presentation.
@MainActor
struct IDESpringModule: IDELanguageModule {
    let id = "spring"

    var sidebarTabs: [IDESidebarTabDescriptor] {
        [IDESidebarTabDescriptor(
            tab: .spring, title: "Spring", systemImage: "leaf", order: 45, tint: .green,
            isAvailable: { $0.spring.isAvailable },
            badge: { workspace in workspace.spring.store.snapshot?.contexts.reduce(0) { $0 + $1.context.model.diagnostics.filter { $0.severity == .error }.count } ?? 0 },
            onShow: { $0.spring.refresh() },
            content: { _ in AnyView(IDESpringPanel()) }
        )]
    }

    func commands(for workspace: IDEWorkspace) -> [EditorCommand] {
        guard workspace.spring.isAvailable else { return [] }
        return [
            EditorCommand(id: "app.spring.show", title: "Spring: Show Tool Window", group: "Spring",
                          action: { [weak workspace] in workspace?.sidebar.showSidebarTab(.spring); workspace?.spring.refresh() }),
            EditorCommand(id: "app.spring.contextGraph", title: "Spring: Show Application Context Graph", group: "Spring",
                          action: { [weak workspace] in
                              guard let workspace else { return }
                              workspace.spring.refresh()
                              if let id = workspace.spring.store.currentContext?.id { workspace.spring.openContextGraph(contextID: id) }
                          }),
            EditorCommand(id: "app.spring.beanGraph", title: "Spring: Show Bean Dependency Graph", group: "Spring",
                          action: { [weak workspace] in
                              guard let workspace else { return }
                              workspace.spring.refresh()
                              workspace.spring.openBeanGraph(focus: nil, direction: .both, store: workspace.spring.store)
                          }),
        ]
    }

    func loadDiagram(_ request: IDEDiagramRequest, settings: IDEDiagramSettings, workspace: IDEWorkspace) async -> IDEDiagramLoad? {
        await IDESpringDiagram.load(request, workspace: workspace)
    }
}
