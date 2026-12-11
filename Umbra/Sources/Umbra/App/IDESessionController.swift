import Foundation
import Observation

/// What the session controller asks of its window: its identity, the stored shape of its state, and
/// the few things a close sets off.
@MainActor
protocol IDESessionHost: AnyObject {
    var windowID: UUID { get }
    var isTornDown: Bool { get }
    /// A blank window opened beside others: nothing worth restoring.
    var isPristine: Bool { get }
    var isAppTerminating: Bool { get }
    var sessionRestoreTask: Task<Void, Never>? { get }
    /// The window's layout, tabs, panels and chats as they are now.
    func makeSession(sidebarWidth: Double?, projectSidebarWidth: Double?, terminalHeight: Double?) -> IDEWindowSession
    /// Puts a stored session back into the window (the restore finishes in `sessionRestoreTask`).
    func loadSession(_ session: IDEWindowSession)
    func adoptWindowID(_ id: UUID)
    /// Recents and preferences, shared by every window.
    func saveSharedState()
    /// The last window with content closes with its folder closed.
    func forgetsFolderWhenClosing() -> Bool
    /// A confirmed close drops the unsaved-edit copies.
    func discardRecoveryCopies()
}

/// When a window's session is written, and for whom: the window's own entry in `windows.json`, nothing
/// for a blank window, the last window alone with its folder closed, and no write once the window
/// closed or the whole list was stored at quit. `IDESessionHost` supplies what is stored.
@MainActor
@Observable
final class IDESessionController {
    @ObservationIgnored private weak var host: (any IDESessionHost)?
    /// Set once the close stored (or dropped) this window's entry, so a later change does not bring it back.
    @ObservationIgnored private var hasStoredSessionForClose = false

    func attach(host: any IDESessionHost) {
        self.host = host
    }

    func save(
        sidebarWidth: Double? = nil,
        projectSidebarWidth: Double? = nil,
        terminalHeight: Double? = nil
    ) {
        // Recents and preferences are shared, so any window may write them. The window layout goes
        // to this window's own entry in `windows.json`; a blank window opened next to others has
        // none (it would only bring back an empty window).
        guard let host, !host.isTornDown, IDEWorkspace.isSessionPersistenceEnabled, !hasStoredSessionForClose else {
            return
        }
        host.saveSharedState()
        if host.isPristine {
            IDEWindowSessionStore.remove(windowID: host.windowID)
            return
        }
        IDEWindowSessionStore.save(host.makeSession(
            sidebarWidth: sidebarWidth,
            projectSidebarWidth: projectSidebarWidth,
            terminalHeight: terminalHeight
        ))
    }

    /// The window is closing. The last window with content stores itself with its folder closed, so
    /// a Dock click opens the Welcome screen; any other window drops its entry, so the next launch
    /// does not bring back a window that was closed on purpose. While quitting the whole list was
    /// stored before any window closed (`IDEWindowRegistry.noteTermination`) and stays as it is.
    func saveForWindowClose() {
        guard let host, !host.isTornDown, IDEWorkspace.isSessionPersistenceEnabled else {
            return
        }
        if host.isAppTerminating {
            return
        }
        hasStoredSessionForClose = true
        // Closing was confirmed: everything was saved, or the user chose to drop what was not.
        host.discardRecoveryCopies()
        if host.forgetsFolderWhenClosing() {
            saveForgettingFolder()
        } else {
            host.saveSharedState()
            IDEWindowSessionStore.remove(windowID: host.windowID)
        }
    }

    /// Stores this window, alone, with the folder closed. Used when the last window with content
    /// closes, so the next open does not bring the folder or its terminal directory back.
    func saveForgettingFolder() {
        guard let host, !host.isTornDown, IDEWorkspace.isSessionPersistenceEnabled else {
            return
        }
        host.saveSharedState()
        IDEWindowSessionStore.replaceAll([
            host.makeSession(sidebarWidth: nil, projectSidebarWidth: nil, terminalHeight: nil)
                .closingFolder(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
        ])
    }

    /// Becomes the window `session` was stored for, so later saves update that entry.
    func adopt(_ session: IDEWindowSession) {
        if let id = session.windowID { host?.adoptWindowID(id) }
    }

    /// Restores `session` into this window as a launch would (its id, layout, tabs, reloaded files
    /// and recovery copies) and waits for it. For tests and the full-app harness, on a workspace
    /// that has not loaded a session yet.
    func restoreAndWait(_ session: IDEWindowSession) async {
        guard let host else { return }
        adopt(session)
        host.loadSession(session)
        await host.sessionRestoreTask?.value
    }
}
