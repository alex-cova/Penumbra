import Foundation
import Observation
import Penumbra

/// What the SwiftUI preview controller asks of its window: the active tab, the open buffers, the
/// SwiftPM and Xcode systems that know the package and its trust, and the Problems list.
@MainActor
protocol IDESwiftUIPreviewHost: IDEEditorAccess {
    var activeSelectedDocument: WorkbenchDocument? { get }
    var notifications: IDENotificationCenter { get }
    var swiftPM: IDESwiftPMProjectSystem { get }
    var xcode: IDEXcodeProjectSystem { get }
    var problems: IDEProblemsStore { get }
}

/// The window's SwiftUI preview: the glue between the session (`SwiftUIPreview/`), the SwiftPM
/// project system that knows the package and its trust, and the chrome that shows the canvas. Owned
/// by `IDEWorkspace` as `swiftUIPreview`; `session` is nil until the canvas was first shown.
@MainActor
@Observable
final class IDESwiftUIPreviewController {
    /// The canvas is docked beside the editor.
    var isVisible = false
    var session: IDESwiftUIPreviewSession?
    /// The document the canvas was last asked to show, so a tab switch is told from any other change.
    @ObservationIgnored private var documentID: UUID?
    @ObservationIgnored private var switchTask: Task<Void, Never>?
    @ObservationIgnored private weak var host: (any IDESwiftUIPreviewHost)?

    func attach(host: any IDESwiftUIPreviewHost) {
        self.host = host
    }

    /// Stops the session and forgets it (the project closes, or the window does).
    func stop() {
        switchTask?.cancel()
        switchTask = nil
        session?.stop()
        session = nil
    }

    /// Hides the canvas and forgets the session (a project change).
    func reset() {
        hide()
        session = nil
    }

    /// Whether the active file is a Swift file in a SwiftPM code target, so a preview can be built.
    var canPreview: Bool {
        guard let host, host.swiftPM.isActive || host.xcode.isActive, let url = host.activeSelectedDocument?.url, url.pathExtension == "swift" else {
            return false
        }
        return package(for: url) != nil
    }

    /// Whether `url` is a Swift file of a SwiftPM code target, so it can be previewed.
    func canPreview(file url: URL) -> Bool {
        guard let host else { return false }
        return (host.swiftPM.isActive || host.xcode.isActive) && url.pathExtension == "swift" && package(for: url) != nil
    }

    /// Opens the canvas on the active file's preview number `blockIndex` (the gutter's eye).
    func show(blockIndex: Int) {
        guard canPreview else {
            host?.notifications.post("Open a Swift file of a SwiftPM package to preview it.", category: .general)
            return
        }
        let session = session ?? makeSession()
        self.session = session
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isVisible = true }
        documentID = host?.activeSelectedDocument?.id
        session.select(blockIndex)
    }

    /// Shows the canvas and builds the active file's preview, or closes it.
    func toggle() {
        if isVisible {
            hide()
            return
        }
        guard canPreview else {
            host?.notifications.post("Open a Swift file of a SwiftPM package to preview it.", category: .general)
            return
        }
        let session = session ?? makeSession()
        self.session = session
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isVisible = true }
        documentID = host?.activeSelectedDocument?.id
        session.refresh()
    }

    func hide() {
        IDEAppearance.Motion.animate(IDEAppearance.Motion.pane) { isVisible = false }
        switchTask?.cancel()
        switchTask = nil
        documentID = nil
        session?.stop()
    }

    /// Shows the preview of the Swift file a tab switch brought to the front. A switch to a file that
    /// is not Swift (or not in a code target) leaves the canvas as it is, and quick switches are
    /// collapsed: only the file that stays selected is built.
    func noteActiveDocumentMayHaveChanged() {
        guard isVisible, let document = host?.activeSelectedDocument,
              document.id != documentID, document.contentKind == .text,
              let url = document.url, url.pathExtension == "swift", package(for: url) != nil else { return }
        documentID = document.id
        switchTask?.cancel()
        switchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, self.isVisible,
                  self.host?.activeSelectedDocument?.id == document.id else { return }
            self.session?.refresh()
        }
    }

    /// Rebuilds the preview after the active file was saved, when the canvas is showing.
    func noteDocumentSaved(_ url: URL?) {
        guard isVisible, let url, url.pathExtension == "swift",
              host?.activeSelectedDocument?.url?.standardizedFileURL == url.standardizedFileURL else { return }
        session?.refresh()
    }

    /// The SwiftPM package or Xcode project target a Swift file is compiled in.
    private func package(for url: URL) -> IDESwiftUIPreviewPackage? {
        guard let host else { return nil }
        let (swiftPM, xcode) = (host.swiftPM, host.xcode)
        if swiftPM.isActive, let manifest = swiftPM.manifest, let root = swiftPM.rootURL,
           let name = manifest.moduleResolver(root: root)(url), let target = manifest.target(named: name),
           target.kind == .regular || target.kind == .executable {
            return IDESwiftUIPreviewPackage(root: root, target: target.name, platforms: manifest.platforms)
        }
        if xcode.isActive, let model = xcode.model {
            // A file in several targets (an app and its extension): the first that is not a test.
            if let name = model.targets(containing: url).first {
                return IDESwiftUIPreviewPackage(
                    root: model.project(of: name).deletingLastPathComponent(), target: name,
                    buildSystem: .xcode(project: model.project(of: name).path)
                )
            }
        }
        return nil
    }

    private func makeSession() -> IDESwiftUIPreviewSession {
        let context = IDESwiftUIPreviewContext(
            activeFile: { [weak self] in
                guard let self, let url = self.host?.activeSelectedDocument?.url else { return nil }
                guard let text = self.host?.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8)) else { return nil }
                return (url, text)
            },
            package: { [weak self] url in self?.package(for: url) },
            ensureTrusted: { [weak self] package in
                guard let host = self?.host else { return false }
                switch package.buildSystem {
                case .swiftPM: return await host.swiftPM.ensureTrusted()
                case .xcode: return await host.xcode.ensureTrusted()
                }
            },
            toolchain: { [weak self] in
                let environment = self?.host?.swiftPM.launchEnvironment
                guard let swift = IDESwiftPMProjectSystem.resolveSwift(environment: environment) else { return nil }
                var toolchain = IDESwiftUIPreviewToolchain.beside(swift: swift)
                if let xcodebuild = IDEXcodeProjectSystem.resolveXcodebuild(environment: self?.host?.xcode.launchEnvironment) {
                    toolchain.xcodebuild = xcodebuild
                }
                return toolchain
            },
            publishDiagnostics: { [weak self] diagnostics in
                self?.host?.problems.setBuildDiagnostics(diagnostics, source: IDEProblemsStore.swiftUIPreviewBuildSource)
            },
            bufferText: { [weak self] url in self?.host?.openBufferText(for: url) }
        )
        return IDESwiftUIPreviewSession(context: context)
    }
}
