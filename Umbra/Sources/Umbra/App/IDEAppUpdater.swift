import AppKit
import Sparkle

/// Sparkle-based automatic updates for release `.app` bundles. Disabled during `swift run` and
/// other non-bundle dev builds that lack `SUFeedURL` in their Info.plist.
@MainActor
enum IDEAppUpdater {
    private static var controller: SPUStandardUpdaterController?

    /// Whether Sparkle is active in this process (release app bundle with a feed URL).
    static var isEnabled: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && (Bundle.main.infoDictionary?["SUFeedURL"] as? String)?.isEmpty == false
    }

    /// Whether the user can manually check for updates right now.
    static var canCheckForUpdates: Bool {
        isEnabled && controller?.updater.canCheckForUpdates == true
    }

    static var automaticallyChecksForUpdates: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    static var automaticallyDownloadsUpdates: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    static func startIfNeeded() {
        // A UI-test launch must not raise Sparkle's update UI over the window the test is driving.
        guard !IDEACPUITestLaunch.isEnabled else { return }
        guard isEnabled, controller == nil else { return }
        // Sparkle reads its state and may talk to the feed as soon as it starts. That work used to
        // sit in `applicationDidFinishLaunching`, ahead of the window. The check still happens on
        // this launch; it waits until the window has had the CPU.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !IDEACPUITestLaunch.isEnabled, controller == nil, isEnabled else { return }
            controller = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
        }
    }

    static func checkForUpdates(_ sender: Any?) {
        controller?.checkForUpdates(sender)
    }
}
