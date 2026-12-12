import AppKit
import EditorIntelligence
import Foundation
import Observation
import SpringIntelligence

/// What the Spring controller asks of its window: the Java index, the editors and tabs it opens.
@MainActor
protocol IDESpringHost: IDEEditorNavigation {
    var javaSupport: IDEJavaSupport { get }
    var notifications: IDENotificationCenter { get }
    var diagrams: IDEDiagramController { get }
    /// Opens `location` in an editor (the editor's own jump).
    func openNavigationLocation(_ location: Location) -> Bool
    func showSpringSidebar()
    /// Find Usages at the caret of the active editor.
    func findReferencesAtCaret()
    func openUntitled(displayName: String, text: String, inRightSplit: Bool, languageIdentifier: String?)
}

/// What the Spring tool window, the editor gutter and the diagrams ask of the window: open a place,
/// run Find Usages for a bean, open a graph, reveal a bean. Owned by `IDEWorkspace` as `spring`; the
/// tool window's state (section, application, bean filter and selection) is `store`.
@MainActor
@Observable
final class IDESpringController {
    @ObservationIgnored let store = IDESpringStore()
    @ObservationIgnored private weak var host: (any IDESpringHost)?

    func attach(host: any IDESpringHost) {
        self.host = host
    }

    /// Loads (or keeps) the tool window's model for the current project.
    func refresh() {
        guard let host else { return }
        store.refresh(indexer: host.javaSupport.springIndexer)
        Task { await host.javaSupport.mirrorSpringModules() }
    }

    /// Whether the Spring tool window is offered: a Spring module was detected in the build model.
    var isAvailable: Bool { host?.javaSupport.hasSpring ?? false }

    /// Opens the source at a Spring location (a bean, an injection point, an import, a diagnostic).
    func openLocation(_ location: SpringSourceLocation, title: String) {
        guard let target = location.editorLocation(displayName: title) else {
            host?.notifications.post("Could not read \(location.url.lastPathComponent).", category: .general)
            return
        }
        _ = host?.openNavigationLocation(target)
    }

    func openBean(_ id: SpringBeanID, in store: IDESpringStore) {
        guard let bean = store.currentContext?.context.model.bean(id) else { return }
        openLocation(bean.location, title: bean.name)
    }

    func openConfigFile(_ url: URL) {
        Task { await host?.openSource(file: url) }
    }

    /// Find Usages of the bean's declaration through the language's own navigation, which adds the bean's injection points.
    func findBeanUsages(_ id: SpringBeanID, in store: IDESpringStore) {
        guard let bean = store.currentContext?.context.model.bean(id) else { return }
        openLocation(bean.location, title: bean.name)
        // The editor has moved to the declaration; Find Usages acts on the caret there.
        host?.findReferencesAtCaret()
    }

    /// Opens the bean dependency graph of an application, optionally around one bean.
    func openBeanGraph(focus: SpringBeanID?, direction: SpringBeanGraphOptions.Direction, store: IDESpringStore, contextID: String? = nil) {
        guard let contextID = contextID ?? store.currentContext?.id else { return }
        host?.diagrams.open(IDESpringDiagramRequest.beanGraph(contextID: contextID, focus: focus, direction: direction, depth: store.graphOptions.depth))
    }

    func openContextGraph(contextID: String) {
        host?.diagrams.open(IDESpringDiagramRequest.contextGraph(contextID: contextID))
    }

    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Opens a new `.http` buffer with a request for the endpoint. Nothing is sent: the user reads it, fills in the sample values
    /// and runs it. The base URL comes from `server.port` when configuration names one, else it is an explicit placeholder.
    func generateHTTPRequest(_ endpoint: SpringEndpoint, config: SpringConfigModel?) {
        let base = SpringHTTPRequest.baseURL(config: config, stack: endpoint.stack)
        host?.openUntitled(displayName: SpringHTTPRequest.suggestedName(for: endpoint),
                     text: SpringHTTPRequest.render(endpoint, base: base, config: config), inRightSplit: false, languageIdentifier: "http")
    }

    /// Find Usages of the handler: requests in `.http` files and tests that the route matches, through the language's navigation.
    func findEndpointReferences(_ endpoint: SpringEndpoint) {
        openLocation(endpoint.handlerLocation, title: endpoint.handlerTitle)
        host?.findReferencesAtCaret()
    }

    /// What Return does in the Endpoints list: open the selected endpoint's handler.
    @discardableResult
    func openSelectedEndpoint(in store: IDESpringStore) -> Bool {
        guard let endpoint = store.selectedEndpoint else { return false }
        openLocation(endpoint.handlerLocation, title: endpoint.handlerTitle)
        return true
    }

    func revealApplication(_ contextID: String, in store: IDESpringStore) {
        store.selectedContextID = contextID
        store.section = .applications
    }

    /// Commands a gutter marker menu issues (`SpringMarkers.Command`). Unknown ids are ignored.
    func performMarkerCommand(_ command: CodeActionCommand) {
        switch command.id {
        case SpringMarkers.Command.reveal:
            guard command.arguments.count >= 2 else { return }
            host?.showSpringSidebar()
            refresh()
            store.reveal(bean: SpringBeanID(raw: command.arguments[1]), contextID: command.arguments[0])
        case SpringMarkers.Command.dependencyGraph:
            guard command.arguments.count >= 2 else { return }
            host?.diagrams.open(IDESpringDiagramRequest.beanGraph(contextID: command.arguments[0], focus: SpringBeanID(raw: command.arguments[1]),
                                                          direction: .both, depth: store.graphOptions.depth))
        case SpringMarkers.Command.revealEndpoint:
            guard command.arguments.count >= 2 else { return }
            host?.showSpringSidebar()
            refresh()
            store.reveal(endpoint: SpringEndpointID(raw: command.arguments[1]), contextID: command.arguments[0])
        case SpringMarkers.Command.copyText:
            guard let text = command.arguments.first else { return }
            copyText(text)
        case SpringMarkers.Command.generateHTTPRequest:
            guard command.arguments.count >= 2 else { return }
            guard let indexStore = host?.javaSupport.springIndexer.store else { return }
            let (contextID, endpointID) = (command.arguments[0], SpringEndpointID(raw: command.arguments[1]))
            Task { @MainActor [weak self] in
                guard let endpoint = await indexStore.endpointIndex(contextID: contextID)?.endpoint(endpointID) else { return }
                self?.generateHTTPRequest(endpoint, config: await indexStore.config())
            }
        case SpringMarkers.Command.contextGraph:
            guard let context = command.arguments.first else { return }
            openContextGraph(contextID: context)
        default:
            break
        }
    }
}
