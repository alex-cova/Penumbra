import AppKit

/// Keeps `NSApp.appearance` in step with the theme, so menus, alerts and file panels are light under a
/// light theme, and tells the preferences when the system switches between light and dark.
///
/// While the preferences match the system, the app has no appearance of its own: only then does
/// `NSApp.effectiveAppearance` report the system's.
@MainActor
final class IDESystemAppearance {
    static let shared = IDESystemAppearance()

    private var systemObservation: NSKeyValueObservation?
    private var themeObserver: IDEAppearanceObserver?

    static var isDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    func start() {
        guard systemObservation == nil else { return }
        systemObservation = NSApp.observe(\.effectiveAppearance) { _, _ in
            Task { @MainActor in IDESystemAppearance.shared.update() }
        }
        themeObserver = IDEAppearanceObserver { IDESystemAppearance.shared.applyToApplication() }
        update()
    }

    /// Reads the system again. Also called when matching is turned on or off.
    func update() {
        guard systemObservation != nil else { return }
        applyToApplication()
        guard IDEPreferences.shared.matchesSystemAppearance else { return }
        IDEPreferences.shared.systemAppearanceDidChange(isDark: Self.isDark)
    }

    private func applyToApplication() {
        let name: NSAppearance.Name? = IDEPreferences.shared.matchesSystemAppearance
            ? nil : (IDEAppearance.scheme.isDark ? .darkAqua : .aqua)
        guard NSApp.appearance?.name != name else { return }
        NSApp.appearance = name.flatMap(NSAppearance.init(named:))
    }
}
