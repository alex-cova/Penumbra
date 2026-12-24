import JavaIntelligence
import Foundation
import Penumbra
import SwiftIntelligence
import TypeScriptIntelligence

/// How the window shows one kind of tab. `showDocument` asks this registry before it falls back to the
/// text editor, so a new kind of tab adds an entry here (and its own `show…Document`) instead of another
/// branch in the hub. Hiding the *other* viewers is each handler's job, because the viewers overlap:
/// the JSON preview shares `diagramViewer`, so a blanket hide would take it from a text tab.
@MainActor
struct IDEDocumentKindHandler {
    let show: (IDEWorkspace, WorkbenchDocument, EditorPane, IDEEditorPaneHost) -> Void
}

/// A file that opens in a viewer of its own instead of a tab: `claims` decides from the URL (its
/// extension or its header), `open` shows it. "Open as Hex" and `asHex` skip these, so the bytes stay
/// reachable. Order matters: the first to claim wins.
@MainActor
struct IDEFileOpenInterceptor {
    let claims: (URL) -> Bool
    let open: (IDEWorkspace, URL) -> Void
}

extension IDEWorkspace {
    /// The tab kinds with their own viewer; `.text` is the editor itself and has no entry.
    static let documentKindHandlers: [WorkbenchDocumentContentKind: IDEDocumentKindHandler] = [
        .profile: IDEDocumentKindHandler { workspace, document, pane, host in
            workspace.showProfileDocument(document, in: pane, host: host)
        },
        .heapDump: IDEDocumentKindHandler { workspace, document, pane, host in
            workspace.showHeapDumpDocument(document, in: pane, host: host)
        },
        .binary: IDEDocumentKindHandler { workspace, document, pane, host in
            workspace.showHexDocument(document, in: pane, host: host)
        },
        .image: IDEDocumentKindHandler { workspace, document, pane, host in
            host.hexViewer.hide()
            host.hideDiffViewer()
            host.diagramViewer.hide()
            workspace.showImageDocument(document, in: pane, host: host)
        },
        .diff: IDEDocumentKindHandler { workspace, document, pane, host in
            host.hexViewer.hide()
            host.diagramViewer.hide()
            workspace.showDiffDocument(document, in: pane, host: host)
        },
        .diagram: IDEDocumentKindHandler { workspace, document, pane, host in
            host.hexViewer.hide()
            host.hideDiffViewer()
            workspace.showDiagramDocument(document, in: pane, host: host)
        },
        .multiBuffer: IDEDocumentKindHandler { workspace, document, pane, host in
            workspace.showMultiBufferDocument(document, in: pane, host: host)
        },
    ]

    /// What closing a tab releases from the pane it was closed in (a viewer detaches its session). Runs
    /// for every tab, in this order, whatever its kind: the stores are keyed by document and ignore ids
    /// they do not hold, so a tab reopened as another kind still lets go.
    static let paneSessionClosers: [(IDEWorkspace, UUID, EditorPane) -> Void] = [
        { $0.diffs.closeDiffSession($1, in: $2) },
        { $0.diagrams.close($1, in: $2) },
        { $0.closeProfileSession($1, in: $2) },
        { $0.closeHeapDumpSession($1, in: $2) },
        { $0.closeMultiBufferSession($1, in: $2) },
    ]

    // MARK: Lifecycle steps
    //
    // What opening and closing a tab sets off around it, as ordered lists: the order is the contract
    // (a step may read what an earlier one left), and `IDEDocumentLifecycleTests` and
    // `IDECloseDocumentSessionsTests` pin it. A feature that must follow a tab adds a step here
    // rather than a line in `openDocument` or `closeDocument`.

    /// The tab was added and is selected, before the layout is rebuilt.
    static let documentOpenedSteps: [(IDEWorkspace, WorkbenchDocument, URL) -> Void] = [
        { workspace, document, _ in workspace.discardUntouchedEmptyFile(keeping: document.id) },
        { workspace, document, url in
            // A decompiled class keeps its `.class` URL and is not the user's file to keep a history of.
            if document.contentKind == .text, !JavaClassFileDecompiler.isClassFile(url) {
                workspace.localHistory.recordBaseline(url)
            }
        },
        { workspace, _, url in workspace.recents.recordFile(url) },
        { workspace, _, _ in workspace.agent.dismissPage() },
        { workspace, _, _ in workspace.mode.leaveTerminalModeForEditor() },
        { workspace, _, _ in workspace.mode.leaveGitModeForEditor() },
    ]

    /// The tab is on screen and its text is synced to the language services.
    static let documentSettledSteps: [(IDEWorkspace, WorkbenchDocument, URL) -> Void] = [
        { workspace, _, url in
            // A newly opened Swift file gets its project-wide findings once the index is ready (an
            // index still being built would make everything look unused).
            guard url.pathExtension == "swift" else { return }
            let opened = url.standardizedFileURL
            Task { [weak workspace] in
                await workspace?.swiftSupport.waitForIndex()
                await MainActor.run { [weak workspace] in
                    guard let workspace else { return }
                    workspace.swiftSupport.runIndexInspections(workspace.diagnostics.openSwiftDocuments().filter { document in
                        document.url?.standardizedFileURL == opened
                    })
                }
            }
        },
    ]

    /// No pane shows the document any more: what belonged to the document itself goes.
    static let documentGoneSteps: [(IDEWorkspace, UUID, WorkbenchDocument?) -> Void] = [
        { workspace, id, _ in workspace.project.forgetAutoRevealed(documentID: id) },
        { workspace, id, document in
            if let document {
                workspace.databaseSupport.closeConsole(workbenchID: id, documentID: document.documentID)
            }
        },
        { workspace, id, _ in workspace.closeHexSession(id) },
        { workspace, id, _ in workspace.closePhotoSession(id) },
        { workspace, id, document in
            // Temporary injections die with the tab; comment injections need no cleanup.
            if let document {
                workspace.manualInjectionStore.clear(forKey: IDEManualInjectionStore.key(
                    url: document.url, displayName: document.displayName))
            }
            workspace.manualInjectionStore.removeDocument(id)
        },
    ]

    /// No tab shows the file any more: what the editor knew about it goes.
    static let fileClosedSteps: [(IDEWorkspace, URL) -> Void] = [
        { workspace, url in workspace.problems.clearEditorDiagnostics(for: url) },
        // Inspections only run on open files; a closed file's rows would be stale (Inspect Code
        // analyses files that are not open).
        { workspace, url in workspace.problems.setInspectionDiagnostics([], for: url) },
        { workspace, url in workspace.dropJavaOverlays(of: url) },
        { workspace, url in
            if SwiftPaths.isSourceFile(url) { workspace.swiftSupport.fileDidClose(url) }
            if TypeScriptPaths.isSourceFile(url) { workspace.typescriptSupport.fileDidClose(url) }
        },
    ]

    static let fileOpenInterceptors: [IDEFileOpenInterceptor] = [
        // A Flight Recorder file is only useful through the profiler.
        IDEFileOpenInterceptor(
            claims: { IDEProfilerController.isFlightRecording($0) },
            open: { workspace, url in
                workspace.recents.recordFile(url)
                workspace.openProfile(file: url)
            }
        ),
        // A heap dump is read by the heap dump analyzer, not loaded as bytes.
        IDEFileOpenInterceptor(
            claims: { url in
                HprofDetector.isHeapDump(at: url) || (HprofDetector.hasHeapDumpExtension(url) && HprofGzip.isGzip(at: url))
            },
            open: { workspace, url in
                workspace.recents.recordFile(url)
                workspace.openHeapDump(file: url)
            }
        ),
        // A jar is a folder of classes: its contents go to the Explorer rather than to a tab.
        IDEFileOpenInterceptor(
            claims: { IDEWorkspace.isJavaArchive($0) },
            open: { workspace, url in workspace.openArchive(url) }
        ),
        // A SQLite database is browsed and queried, not read as bytes. Its header decides, not its
        // extension; listing the extension under Settings ▸ Hex opts it back into the hex editor.
        IDEFileOpenInterceptor(
            claims: { IDEWorkspace.isSQLiteDatabase($0) },
            open: { workspace, url in
                workspace.recents.recordFile(url)
                workspace.addSQLiteFiles([url])
            }
        ),
    ]

    /// A closed Java file no longer overlays the index with its buffer.
    func dropJavaOverlays(of url: URL) {
        guard url.pathExtension == "java" else { return }
        let index = javaSupport.nameIndex
        let roles = javaSupport.roleIndex
        Task {
            await index.removeOverlay(url)
            await roles.removeOverlay(url)
        }
    }

    /// Opens `url` in its own viewer if an interceptor claims it; false if it should open as a tab.
    func interceptOpen(_ url: URL) -> Bool {
        guard let interceptor = Self.fileOpenInterceptors.first(where: { $0.claims(url) }) else {
            return false
        }
        interceptor.open(self, url)
        return true
    }
}
