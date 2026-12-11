import AppKit
import JavaIntelligence
import Penumbra
import UniformTypeIdentifiers

/// Flight Recorder profiles as editor tabs: opening a recording (from a profiled run, the Explorer,
/// Finder or File ▸ Open Profiler Recording…), the tab's viewer, and the window's side of
/// `IDEProfilerController` (sessions, line hints, baselines and recents live there).
extension IDEWorkspace {
    // MARK: - Opening

    /// Opens `url` in a profile tab, or selects the tab already showing it. A file in a run's folder
    /// brings its siblings (a Gradle test run writes one recording per JVM).
    func openProfile(file url: URL) {
        let recordings = IDEProfilerController.recordings(sharingFolderWith: url)
        openProfile(recordings: recordings, title: url.lastPathComponent, runID: nil, project: project.rootURL)
    }

    func openProfile(recordings: [URL], title: String, runID: String?, project: URL?) {
        guard let first = recordings.first else { return }
        // A run that was watched live reads its recording in the tab it already has.
        if let runID, let live = profiler.sessions.liveSession(runID: runID) {
            live.session.finishLive(recordings: recordings)
            for pane in workbench.panes {
                guard let document = pane.documents.first(where: { $0.id == live.documentID }) else { continue }
                // The tab is the recording's from here on: restored with the session, found by its file.
                document.url = first
                selectTab(live.documentID, in: pane.id)
            }
            return
        }
        let standard = first.standardizedFileURL
        for pane in workbench.panes {
            for document in pane.documents where document.contentKind == .profile {
                if document.url?.standardizedFileURL == standard {
                    selectTab(document.id, in: pane.id)
                    return
                }
            }
        }
        let document = WorkbenchDocument(displayName: title)
        document.contentKind = .profile
        document.url = first
        profiler.sessions.register(profiler.makeSession(recordings: recordings, title: title, runID: runID), for: document.id)
        presentDiagramDocument(document)
    }

    /// Opens an Instruments recording of a Swift program: exported with `xctrace` and parsed in the tab, which then
    /// looks like a Java profile (flame graph, hot methods, call tree, per-thread).
    func openSwiftProfile(trace: URL, title: String, root: URL?) {
        let document = WorkbenchDocument(displayName: title)
        document.contentKind = .profile
        let session = profiler.makeSession(recordings: [trace], title: title, runID: nil)
        session.sourceLoader = { try await IDESwiftRunProvider.loadTimeProfile(trace: trace) }
        // A Swift frame's "class" is its binary: a frame of the program's binary carries its
        // source file and opens it, while a system frame without one says so.
        session.openFrame = { [weak self] _, line, sourcePath in
            guard let path = sourcePath, !path.isEmpty else {
                self?.reportRunProblem("This frame has no recorded source file, so there is nothing to open.")
                return
            }
            self?.revealDebugStop(file: URL(fileURLWithPath: path), line: max(line, 1))
        }
        let swiftTargets = Set(swiftPM.manifest?.targets.map(\.name) ?? [])
        let xcodeTargets = Set(xcode.model?.targets.map(\.name) ?? [])
        session.classifyClass = { module in
            if swiftTargets.contains(module) || xcodeTargets.contains(module) { return .project }
            // The platform's own libraries (dyld, libswiftCore, libsystem_c, …) play the part the JDK does for Java.
            if module.hasPrefix("lib") || module == "dyld" || module.isEmpty { return .jdk }
            return .library
        }
        profiler.sessions.register(session, for: document.id)
        presentDiagramDocument(document)
    }

    // MARK: - Live

    func beginLiveProfile(
        title: String, runID: String, snapshotDirectory: URL, jcmd: URL?, jps: URL?,
        processID: (@MainActor () -> Int32?)?
    ) {
        guard IDEPreferences.shared.javaProfileShowsLiveCharts else { return }
        let session = profiler.makeSession(recordings: [], title: "Profile: \(title)", runID: runID)
        session.stopRun = { [weak self] in self?.stopRunning() }
        session.openSnapshot = { [weak self] url in
            self?.openProfile(recordings: [url], title: "Snapshot: \(title)", runID: nil, project: self?.project.rootURL)
        }
        session.openHeapDump = { [weak self] url in
            self?.openHeapDump(file: url)
        }
        let monitor = IDEProfilerLiveMonitor(
            runID: runID, jcmd: jcmd, jps: jps, snapshotDirectory: snapshotDirectory.appendingPathComponent("snapshots"),
            knownProcessID: processID
        )
        monitor.heapDumpDirectory = Self.heapDumpFolder()
        let document = WorkbenchDocument(displayName: "Profile: \(title)")
        document.contentKind = .profile
        // Live before the tab shows: showing a session that is still idle reads its recording.
        session.beginLive(monitor: monitor)
        profiler.sessions.register(session, for: document.id)
        presentDiagramDocument(document)
    }

    func hasLiveProfile(runID: String) -> Bool {
        profiler.sessions.hasLiveProfile(runID: runID)
    }

    func endLiveProfile(runID: String, failure: String) {
        profiler.sessions.failLive(runID: runID, failure: failure)
    }

    /// File ▸ Open Profiler Recording…
    func chooseProfilerRecording() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Java Flight Recorder file."
        if let type = UTType(filenameExtension: "jfr") { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        recordRecentFile(url)
        openProfile(file: url)
    }

    // MARK: - Tabs

    /// Reopen as Hex for a profile tab: the same tab shows the file's bytes.
    func reopenProfileTabAsHex(documentID: UUID) {
        for pane in workbench.panes {
            guard let document = pane.documents.first(where: { $0.id == documentID }) else { continue }
            closeProfileSession(document.id, in: pane)
            Task { await reopenAsHex(document) }
            return
        }
    }

    func closeProfileSession(_ documentID: UUID, in pane: EditorPane) {
        guard let session = profiler.removeSession(for: documentID) else { return }
        hostCache.peek(pane.id)?.profileViewer.detach(session)
        session.cancel()
    }

    /// Puts a profile tab's viewer over the pane's editor, keeping the text document it replaces.
    func showProfileDocument(_ document: WorkbenchDocument, in pane: EditorPane, host: IDEEditorPaneHost) {
        var session = profiler.sessions.session(for: document.id)
        if session == nil {
            // A tab restored with the session: its file is the recording, or the tab goes.
            guard let url = document.url, FileManager.default.fileExists(atPath: url.path) else {
                let id = document.id
                Task { @MainActor [weak self] in self?.closeTab(id, in: pane.id) }
                return
            }
            let made = profiler.makeSession(
                recordings: IDEProfilerController.recordings(sharingFolderWith: url), title: document.displayName, runID: nil
            )
            profiler.sessions.register(made, for: document.id)
            session = made
        }
        guard let session else { return }
        // Looking at a recording makes it the one the editors' line hints follow.
        profiler.follow(session)
        changeMarkers.hide(on: host.textView)
        if let previousID = host.loadedDocumentID,
           previousID != document.id,
           let previous = pane.documents.first(where: { $0.id == previousID }),
           previous.contentKind == .text {
            syncTextViewToDocument(host.textView, document: previous, from: host)
            previous.pendingState = host.textView.makeCapturedState()
        }
        host.markdownPreviewController.closeIfNotMarkdown()
        host.hideJSONDiagram(hidingViewer: false)
        host.hideCSVTable()
        host.imageViewerController.hide()
        host.hideDiffViewer()
        host.diagramViewer.hide()
        host.hexViewer.hide()
        host.profileViewer.show(session)
        host.loadedDocumentID = document.id
        host.loadedGeneration = document.contentGeneration
        if pane.id == workbench.activePaneID {
            host.profileViewer.focus()
        }
    }

    func openRecentProfile(_ profile: JavaRecentProfile) {
        openProfile(
            recordings: profile.recordings, title: "Profile: \(profile.title)", runID: profile.run.id,
            project: project.rootURL
        )
    }

    /// Hints in the editors that have costs for their file, blame (or nothing) in the others, and the
    /// hot-line tint repainted.
    func refreshAnnotationColumnsInOpenEditors() {
        for pane in workbench.panes {
            guard let textView = hostCache.peek(pane.id)?.textView,
                  pane.selectedDocument?.contentKind == .text else { continue }
            let url = pane.selectedDocument?.url
            if profiler.hintsOwnAnnotations(of: url) {
                profiler.applyLineHints(to: textView, url: url)
            } else {
                blame.refresh(textView: textView, url: url, git: gitStatus, force: true)
            }
        }
        refreshExecutionLineBackgrounds()
    }
}

/// The window as `IDEProfilerController` sees it.
extension IDEWorkspace: IDEProfilerHost {
    func projectJDK() async -> JDKInstallation? {
        await javaSupport.jdk.resolve(minimumFeatureVersion: nil)?.installation
    }

    func indexedSourceFile(ofClass qualifiedName: String) async -> URL? {
        if let stub = await javaSupport.javaIndex.classStub(qualifiedName: qualifiedName), case .source(let url, _) = stub.origin {
            return url
        }
        return nil
    }

    func revealSource(file: URL, line: Int) {
        revealDebugStop(file: file, line: line)
    }

    func openSource(file: URL) async {
        await openDocument(from: file)
    }

    func showJavaSettings() {
        requestedSettingsDomain = .java
        showSettings()
    }

    func refreshAnnotationColumns() {
        refreshAnnotationColumnsInOpenEditors()
    }
}
