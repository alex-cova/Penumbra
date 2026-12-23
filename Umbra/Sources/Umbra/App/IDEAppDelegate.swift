import AppKit
import SwiftUI

/// SwiftUI `@main` + `swift run` (no app bundle) leaves the process at the default
/// `.prohibited` activation policy, so windows can appear but never become key.
/// Restore `.regular` before activation, then key the windows after SwiftUI creates them.
@MainActor
public final class IDEAppDelegate: NSObject, NSApplicationDelegate {
    /// SwiftUI's `NSApplicationDelegateAdaptor` installs an internal `NSApp.delegate` wrapper,
    /// so `NSApp.delegate as? IDEAppDelegate` always fails. The adaptor-owned instance is kept here.
    static weak var shared: IDEAppDelegate?

    /// Called when the dock icon is clicked and every window has been closed. Wired from
    /// `IDEWindowReopenBridge` so SwiftUI can open a fresh `WindowGroup` window.
    var onReopenWithoutVisibleWindows: (() -> Void)?

    public override init() {
        super.init()
        Self.shared = self
    }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        IDELaunchSignposts.event("willFinishLaunching")
        NSApp.setActivationPolicy(.regular)
        Self.installApplicationIconIfNeeded()
        // The session file is what the first window restores. Reading it here overlaps the
        // workspace's construction; `loadAll` waits only for whatever is still left.
        IDESessionLaunchCache.start()
        // Before the first window: its editor theme may be one of the user's.
        IDEUserFiles.loadAtLaunch()
        IDEPreferences.shared.applyTheme()
        // Also before the first window, so it does not open in one appearance and switch to the other.
        IDESystemAppearance.shared.start()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        IDELaunchSignposts.event("didFinishLaunching")
        IDEAppUpdater.startIfNeeded()
        // PostHog error tracking and analytics: both off unless turned on in Settings ▸ Privacy.
        IDETelemetry.shared.start(launchProperties: Self.telemetryLaunchProperties())
        IDEMCPServerController.shared.startIfEnabled()
        IDESecondaryShortcutMonitor.install()
        // Remember the simulator devices Umbra boots, so a crash does not strand them.
        let ledger = IDESimulatorService.defaultLedgerURL
        Task { await IDESimulatorService.shared.enableLedger(at: ledger) }
        Task { @MainActor in
            Self.activateAndKeyWindows()
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        var handled = false
        // Settings counts as a visible window to AppKit, but a Dock click with only Settings open
        // still has to bring an editor window back.
        let hasVisibleEditor = Self.restorableWindows().contains { $0.isVisible }
        if !flag || !hasVisibleEditor {
            let hidden = Self.restorableWindows().filter { !$0.isVisible }
            if hidden.isEmpty {
                if let reopen = onReopenWithoutVisibleWindows {
                    handled = true
                    IDEWindowRegistry.shared.openWindowForReopen(reopen)
                }
            } else {
                handled = true
                for window in hidden {
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
        Self.activateAndKeyWindows()
        // Returning true makes SwiftUI run its own reopen, which opens a window of its own next to
        // the one made above: the first restores the last project and the second starts empty.
        return !handled
    }

    /// Files or folders dropped on the Dock icon, opened with Open With, or `open -a Umbra <path>`.
    /// A folder becomes the project; files open as tabs (`IDEWorkspace.openDroppedURLs`). They go
    /// to the active window through `IDEWindowRegistry`, which holds them until a window exists.
    public func application(_ application: NSApplication, open urls: [URL]) {
        IDEWindowRegistry.shared.open(urls: urls)
        if IDEWindowRegistry.shared.activeWorkspace != nil {
            Self.activateAndKeyWindows()
        }
    }

    /// The tab bar's + button and File > New Window Tab reach here through the responder chain.
    @objc func newWindowForTab(_ sender: Any?) {
        IDEWindowRegistry.shared.openNewTab()
    }

    /// Saves the unsaved editors of every window, then one prompt for what could not be saved.
    /// Saving is asynchronous, so a quit with unsaved editors waits (`terminateLater`) for it.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let registry = IDEWindowRegistry.shared
        for workspace in registry.workspaces {
            if let message = workspace.databaseSupport.closeBlocker {
                workspace.notifyDatabaseCloseBlocker(message)
                return .terminateCancel
            }
        }
        if IDEAIProjectThreads.shared.background.contains(where: { $0.agent.activeThreadCount > 0 }) {
            var alert = IDEAlert.confirm(
                "Stop background agents and quit?",
                detail: "Background projects stay active while Umbra is running. Quitting interrupts their active threads.",
                confirm: "Stop and Quit")
            guard alert.runModal() == alert.confirmIndex else { return .terminateCancel }
        }
        guard registry.hasUnsavedDocuments else {
            registry.noteTermination()
            return .terminateNow
        }
        Task { @MainActor in
            let proceed = await registry.confirmQuit()
            if proceed { registry.noteTermination() }
            NSApp.reply(toApplicationShouldTerminate: proceed)
        }
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) {
        IDEMCPServerController.shared.applicationWillTerminate()
        IDEWindowRegistry.shared.saveSessionsForTermination()
        IDEWindowRegistry.shared.tearDownAll()
        // A booted device is a few hundred MB: it does not outlive the app that started it.
        IDESimulatorService.shared.shutdownBootedByUsBlocking()
        // Last: a short, bounded wait to send what is queued (nothing when both switches are off).
        IDETelemetry.shared.applicationWillTerminate()
    }

    /// `app launched` properties: a few app settings, never anything about files or projects.
    private static func telemetryLaunchProperties() -> [String: IDETelemetryValue] {
        let preferences = IDEPreferences.shared
        return [
            "keymap": .string(preferences.keymapPreset.rawValue),
            "startup_mode": .string(preferences.startupMode.rawValue),
            "vim_mode": .bool(preferences.vimMode),
            "inline_completion": .bool(preferences.inlineCompletionEnabled),
            "edit_prediction": .bool(preferences.editPredictionEnabled),
            "bundled_app": .bool(Bundle.main.bundleURL.pathExtension == "app"),
        ]
    }

    /// The editor windows. The Settings window is left out: SwiftUI keeps it after it is closed, and
    /// reopening it here made a Dock click show Settings instead of (or beside) the editor.
    private static func restorableWindows() -> [NSWindow] {
        let settings = IDESettingsPresentation.shared.window
        return NSApp.windows.filter { $0.canBecomeKey && $0.level == .normal && $0 !== settings }
    }

    private static func activateAndKeyWindows() {
        NSApp.activate(ignoringOtherApps: true)
        for window in restorableWindows() {
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// `swift run` and the Xcode dev target ship no `UmbraIcon.icns` in the bundle, so the dock falls
    /// back to the generic executable icon even though release `build-app.sh` bundles one.
    private static func installApplicationIconIfNeeded() {
        guard NSApp.applicationIconImage == nil else { return }
        for bundle in resourceBundles {
            if let image = loadApplicationIcon(from: bundle) {
                NSApp.applicationIconImage = image
                return
            }
        }
    }

    private static var resourceBundles: [Bundle] {
        var bundles = [Bundle.main]
        #if SWIFT_PACKAGE
        bundles.append(Bundle.module)
        #endif
        return bundles
    }

    private static func loadApplicationIcon(from bundle: Bundle) -> NSImage? {
        if let url = bundle.url(forResource: "UmbraIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let url = bundle.url(forResource: "umbra", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 512, height: 512)
            return image
        }
        return nil
    }
}

/// Keeps `IDEAppDelegate.onReopenWithoutVisibleWindows` wired to SwiftUI's `openWindow` action.
struct IDEWindowReopenBridge: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear(perform: register)
    }

    private func register() {
        guard let delegate = IDEAppDelegate.shared else { return }
        delegate.onReopenWithoutVisibleWindows = {
            openWindow(id: "main")
        }
        IDESettingsPresentation.shared.setOpenWindowAction {
            openWindow(id: "settings")
        }
        IDEWindowRegistry.shared.setOpenWindowAction {
            openWindow(id: "main")
        }
    }
}
