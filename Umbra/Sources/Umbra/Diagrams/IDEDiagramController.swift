import AppKit
import JavaIntelligence
import Observation
import Penumbra

/// What the diagram controller asks of its window: the project services its loaders read, the open
/// buffers, and the tab and viewer glue that needs the panes.
@MainActor
protocol IDEDiagramHost: IDEEditorAccess, IDEEditorNavigation {
    var javaSupport: IDEJavaSupport { get }
    var gradle: IDEGradleProjectSystem { get }
    var maven: IDEMavenProjectSystem { get }
    var notifications: IDENotificationCenter { get }
    var hasOpenProject: Bool { get }
    var projectRootURL: URL? { get }
    /// The selected tab of the active pane.
    var activeSelectedDocument: WorkbenchDocument? { get }
    /// Every open diagram tab: its document and the pane showing it.
    func diagramTabs() -> [(documentID: UUID, paneID: UUID)]
    func selectDiagramTab(_ documentID: UUID, in paneID: UUID)
    /// Opens a diagram tab (already registered with its session) in the active pane.
    func presentDiagramDocument(_ document: WorkbenchDocument)
    func detachDiagramViewer(_ session: IDEDiagramSession, from pane: EditorPane)
    /// Offers `request` to each language module and project system; nil when none owns it.
    func loadModuleDiagram(_ request: IDEDiagramRequest, settings: IDEDiagramSettings) async -> IDEDiagramLoad?
    /// Opens a source file at a byte range (a Spring bean's declaration).
    func openSourceRange(_ url: URL, range: Range<Int>)
}

/// Class and dependency diagrams: opening them as editor tabs from the Java menu, the editor, the
/// Explorer and the Gradle sidebar, and what their sessions need from the window (the index, open
/// buffers, Gradle). Owned by `IDEWorkspace` as `diagrams`; the tab sessions are in `store`.
@MainActor
@Observable
final class IDEDiagramController {
    @ObservationIgnored let store = IDEDiagramSessionStore()
    @ObservationIgnored private weak var host: (any IDEDiagramHost)?

    func attach(host: any IDEDiagramHost) {
        self.host = host
    }

    // MARK: - Opening

    /// Opens `request` in a diagram tab, or selects the tab already showing it. `minimumNeighbourDepth` is
    /// the least number of neighbouring types a new class diagram should include.
    func open(_ request: IDEDiagramRequest, minimumNeighbourDepth: Int = 0) {
        guard let host else { return }
        for tab in host.diagramTabs() where store.session(for: tab.documentID)?.request.id == request.id {
            host.selectDiagramTab(tab.documentID, in: tab.paneID)
            return
        }
        let document = WorkbenchDocument(displayName: request.title)
        document.contentKind = .diagram
        store.register(makeSession(request, minimumNeighbourDepth: minimumNeighbourDepth), for: document.id)
        host.presentDiagramDocument(document)
    }

    /// The Java file of the selected editor tab, if there is one.
    var activeJavaFileURL: URL? {
        guard let document = host?.activeSelectedDocument,
              document.contentKind == .text,
              let url = document.url,
              url.pathExtension.lowercased() == "java" else { return nil }
        return url
    }

    var canShowClassDiagram: Bool { host?.hasOpenProject ?? false }

    func showClassDiagramForActiveFile() {
        guard let url = activeJavaFileURL else {
            showClassDiagramForProject()
            return
        }
        showClassDiagram(forFile: url)
    }

    func showClassDiagram(forFile url: URL) {
        open(.classes(.file(url)))
    }

    func showClassDiagramForActivePackage() {
        guard let url = activeJavaFileURL, let name = javaPackageName(ofFile: url) else {
            host?.notifications.post("Open a Java file in a package to diagram its package.", category: .general)
            return
        }
        open(.classes(.package(name)))
    }

    func showClassDiagram(forDirectory url: URL) {
        guard let name = javaPackageName(ofDirectory: url) else {
            host?.notifications.post("That folder is not a Java package.", category: .general)
            return
        }
        open(.classes(.package(name)))
    }

    /// An Explorer row: a Java file, a package folder, or a source root (the whole project).
    func showClassDiagram(forExplorerItem url: URL) {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        guard isDirectory.boolValue else {
            showClassDiagram(forFile: url)
            return
        }
        let path = url.standardizedFileURL.path
        let isSourceRoot = (host?.javaSupport.buildSystem?.sourceRootPaths ?? []).contains { URL(fileURLWithPath: $0).standardizedFileURL.path == path }
        if isSourceRoot || host?.projectRootURL?.standardizedFileURL.path == path {
            showClassDiagramForProject()
        } else {
            showClassDiagram(forDirectory: url)
        }
    }

    func showClassDiagramForProject() {
        open(.classes(.project))
    }

    func showGradleModuleDiagram() {
        guard host?.gradle.isActive == true else {
            host?.notifications.post("This is not a Gradle project.", category: .gradle)
            return
        }
        open(.gradleModules)
    }

    func showMavenModuleDiagram() {
        guard host?.maven.isActive == true, host?.gradle.isActive != true else {
            host?.notifications.post("This is not a Maven project.", category: .maven)
            return
        }
        open(.mavenModules)
    }

    /// The libraries of a Maven module: the one given, else the module of the active file, else the root.
    func showMavenDependencyDiagram(modulePath: String? = nil) {
        guard host?.maven.isActive == true, host?.gradle.isActive != true else {
            host?.notifications.post("This is not a Maven project.", category: .maven)
            return
        }
        let path = modulePath ?? gradleProjectPath(containing: host?.activeSelectedDocument?.url) ?? ":"
        open(.mavenLibraries(modulePath: path))
    }

    /// The libraries of a Gradle project: the one given, else the module of the active file, else the root.
    func showGradleDependencyDiagram(projectPath: String? = nil) {
        guard host?.gradle.isActive == true else {
            host?.notifications.post("This is not a Gradle project.", category: .gradle)
            return
        }
        let path = projectPath ?? gradleProjectPath(containing: host?.activeSelectedDocument?.url) ?? ":"
        open(.gradleLibraries(projectPath: path, configuration: IDEDiagramSettings.load().libraryConfiguration))
    }

    /// Editor context-menu items for a Java file.
    func contextMenuItems(url: URL?) -> [NSMenuItem] {
        guard let url, url.pathExtension.lowercased() == "java" else { return [] }
        return [
            .separator(),
            IDEClosureMenuItem(title: "Show Class Diagram") { [weak self] in
                self?.showClassDiagram(forFile: url)
            },
        ]
    }

    // MARK: - Names

    func gradleProjectPath(containing url: URL?) -> String? {
        guard let url, let model = host?.javaSupport.projectModel else { return nil }
        let path = url.standardizedFileURL.path
        return model.subprojects
            .filter { path == $0.directory.standardizedFileURL.path || path.hasPrefix($0.directory.standardizedFileURL.path + "/") }
            .max { $0.directory.standardizedFileURL.path.count < $1.directory.standardizedFileURL.path.count }?
            .path
    }

    func javaPackageName(ofFile url: URL) -> String? {
        let text = host?.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard let range = text.range(of: #"(?m)^\s*package\s+([\w.]+)\s*;"#, options: .regularExpression) else { return nil }
        let match = text[range]
        guard let nameStart = match.range(of: "package")?.upperBound else { return nil }
        let name = match[nameStart...].trimmingCharacters(in: CharacterSet(charactersIn: "; \t\r\n"))
        return name.isEmpty ? nil : name
    }

    func javaPackageName(ofDirectory url: URL) -> String? {
        let path = url.standardizedFileURL.path
        for root in host?.javaSupport.buildSystem?.sourceRootPaths ?? [] {
            let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
            guard path.hasPrefix(rootPath + "/") else { continue }
            let relative = path.dropFirst(rootPath.count + 1)
            return relative.split(separator: "/").joined(separator: ".")
        }
        return nil
    }

    // MARK: - Sessions

    private func makeSession(_ request: IDEDiagramRequest, minimumNeighbourDepth: Int) -> IDEDiagramSession {
        var settings = IDEDiagramSettings.load()
        settings.neighbourDepth = max(settings.neighbourDepth, minimumNeighbourDepth)
        let session = IDEDiagramSession(request: request, settings: settings)
        guard let host else { return session }
        let java = host.javaSupport
        let gradle = host.gradle
        let readBuffer: @MainActor @Sendable (URL) -> String? = { [weak self] url in self?.host?.openBufferText(for: url) }
        session.load = { [weak self] request, settings in
            if request.isClassDiagram, let scope = request.classScope {
                let builder = JavaClassGraphBuilder(
                    index: java.javaIndex,
                    openBuffer: { url in await readBuffer(url) }
                )
                let graph = await builder.build(scope: scope, options: settings.classOptions)
                return IDEDiagramDocumentBuilder.load(from: graph, title: request.title)
            }
            if request.id == IDEDiagramRequest.gradleModules.id {
                guard let graph = gradle.moduleDependencyGraph else {
                    let message = gradle.isBusy
                        ? "Gradle is still syncing the project. Reload the diagram when it finishes."
                        : "The Gradle project has not been synced yet. Reload the Gradle project, then try again."
                    return IDEDiagramLoad(document: .empty(title: request.title), failure: message)
                }
                return IDEDiagramDocumentBuilder.load(
                    from: graph, title: request.title, emptyMessage: "This Gradle build has no project modules."
                )
            }
            if request.offersConfigurationPicker, let projectPath = request.gradleProjectPath {
                let configuration = settings.libraryConfiguration
                let emptyMessage = "\(configuration) has no dependencies in this project."
                switch await gradle.resolveDependencyGraph(projectPath: projectPath, configuration: configuration) {
                case let .failure(.message(text)):
                    return IDEDiagramLoad(document: .empty(title: request.title), emptyMessage: emptyMessage, failure: text)
                case let .success(graph):
                    return IDEDiagramDocumentBuilder.load(from: graph, title: request.title, emptyMessage: emptyMessage)
                }
            }
            if let loaded = await self?.host?.loadModuleDiagram(request, settings: settings) {
                return loaded
            }
            return IDEDiagramLoad(document: .empty(title: request.title), failure: "This diagram is unavailable.")
        }
        session.relatedTypeDiagram = { [weak session] node in
            guard node.kind.isType, session?.request.id.hasPrefix("classes:") == true else { return nil }
            return (IDEDiagramRequest.classes(.types([node.key])), 1)
        }
        session.relatedDependencyDiagram = { [weak self] node, configuration in
            guard node.kind == .project, node.key.hasPrefix("project:") else { return nil }
            let path = String(node.key.dropFirst("project:".count))
            if self?.host?.javaSupport.maven.isActive == true, self?.host?.javaSupport.gradle.isActive != true {
                return IDEDiagramRequest.mavenLibraries(modulePath: path)
            }
            return IDEDiagramRequest.gradleLibraries(projectPath: path, configuration: configuration)
        }
        session.invalidateCaches = { gradle.invalidateDependencyGraphs() }
        session.openSource = { [weak self] url in
            Task { @MainActor [weak self] in await self?.host?.openSource(file: url) }
        }
        session.openSourceRange = { [weak self] url, range in
            self?.host?.openSourceRange(url, range: range)
        }
        session.openDiagram = { [weak self] request, depth in
            self?.open(request, minimumNeighbourDepth: depth)
        }
        return session
    }

    func close(_ documentID: UUID, in pane: EditorPane) {
        guard let session = store.removeSession(for: documentID) else { return }
        host?.detachDiagramViewer(session, from: pane)
        session.cancel()
    }

    func closeAll() {
        store.closeAll()
    }

    /// After the project's sources were re-indexed or Gradle re-synced, open diagrams of that kind redraw.
    func reload(classes: Bool) {
        store.reload(classes: classes)
    }
}
