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
            start()
        }
    }

    private static func start() {
        guard !IDEACPUITestLaunch.isEnabled, isEnabled, controller == nil else { return }
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    /// Starts Sparkle first when the user asks before the delayed start. The menu item is enabled by `isEnabled`
    /// alone: SwiftUI builds the menu once and is not told when Sparkle's own state changes.
    static func checkForUpdates(_ sender: Any?) {
        start()
        controller?.checkForUpdates(sender)
    }
}
