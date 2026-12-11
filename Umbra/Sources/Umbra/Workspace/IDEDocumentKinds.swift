import JavaIntelligence
import Foundation
import Penumbra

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
    ]

    /// What closing a tab releases from the pane it was closed in (a viewer detaches its session). Runs
    /// for every tab, in this order, whatever its kind: the stores are keyed by document and ignore ids
    /// they do not hold, so a tab reopened as another kind still lets go.
    static let paneSessionClosers: [(IDEWorkspace, UUID, EditorPane) -> Void] = [
        { $0.closeDiffSession($1, in: $2) },
        { $0.closeDiagramSession($1, in: $2) },
        { $0.closeProfileSession($1, in: $2) },
        { $0.closeHeapDumpSession($1, in: $2) },
    ]

    /// What closing the last pane showing a document releases for the document itself.
    static let documentSessionClosers: [(IDEWorkspace, UUID) -> Void] = [
        { $0.closeHexSession($1) },
        { $0.closePhotoSession($1) },
    ]

    static let fileOpenInterceptors: [IDEFileOpenInterceptor] = [
        // A Flight Recorder file is only useful through the profiler.
        IDEFileOpenInterceptor(
            claims: { IDEProfilerController.isFlightRecording($0) },
            open: { workspace, url in
                workspace.recordRecentFile(url)
                workspace.openProfile(file: url)
            }
        ),
        // A heap dump is read by the heap dump analyzer, not loaded as bytes.
        IDEFileOpenInterceptor(
            claims: { url in
                HprofDetector.isHeapDump(at: url) || (HprofDetector.hasHeapDumpExtension(url) && HprofGzip.isGzip(at: url))
            },
            open: { workspace, url in
                workspace.recordRecentFile(url)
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
                workspace.recordRecentFile(url)
                workspace.addSQLiteFiles([url])
            }
        ),
    ]

    /// Opens `url` in its own viewer if an interceptor claims it; false if it should open as a tab.
    func interceptOpen(_ url: URL) -> Bool {
        guard let interceptor = Self.fileOpenInterceptors.first(where: { $0.claims(url) }) else {
            return false
        }
        interceptor.open(self, url)
        return true
    }
}
