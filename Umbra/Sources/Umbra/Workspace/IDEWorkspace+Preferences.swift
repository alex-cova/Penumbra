import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra
import SwiftIntelligence
import SwiftUI

/// View toggles and their bindings, and applying preferences to the window's editors.
extension IDEWorkspace {

    func toggleInlayHints() {
        if let root = project.rootURL, let visibility = preferences.inlayHintsOverride(for: root) {
            preferences.setInlayHintsOverride(!visibility, for: root)
        } else {
            preferences.inlayHintsEnabled.toggle()
        }
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    func toggleMinimap() {
        preferences.showMinimap.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    func toggleLineNumbers() {
        preferences.showLineNumbers.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    func toggleFolding() {
        preferences.isLineFoldingEnabled.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    func toggleWordWrap() {
        preferences.wrapLines.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    public func toggleTypewriterScrolling() {
        preferences.isTypewriterScrollingEnabled.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    public func toggleDistractionFreeMode() {
        preferences.isDistractionFreeModeEnabled.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    public func toggleFocusMode() {
        preferences.isFocusModeEnabled.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    public func toggleFocusModeToolbarFade() {
        preferences.isFocusModeToolbarFadeEnabled.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    func toggleMetalRendering() {
        preferences.isMetalRenderingEnabled.toggle()
        applyPreferencesToAllHosts()
        focusActiveEditor()
    }

    public var showLineNumbersBinding: Binding<Bool> {
        preferenceBinding(\.showLineNumbers)
    }

    public var isLineFoldingEnabledBinding: Binding<Bool> {
        preferenceBinding(\.isLineFoldingEnabled)
    }

    public var wrapLinesBinding: Binding<Bool> {
        preferenceBinding(\.wrapLines)
    }

    public var showMinimapBinding: Binding<Bool> {
        preferenceBinding(\.showMinimap)
    }

    public var showScrollbarsBinding: Binding<Bool> {
        preferenceBinding(\.showScrollbars)
    }

    public var isMetalRenderingEnabledBinding: Binding<Bool> {
        preferenceBinding(\.isMetalRenderingEnabled)
    }

    public var isTypewriterScrollingEnabledBinding: Binding<Bool> {
        preferenceBinding(\.isTypewriterScrollingEnabled)
    }

    public var isDistractionFreeModeEnabledBinding: Binding<Bool> {
        preferenceBinding(\.isDistractionFreeModeEnabled)
    }

    public var isFocusModeEnabledBinding: Binding<Bool> {
        preferenceBinding(\.isFocusModeEnabled)
    }

    public var isFocusModeToolbarFadeEnabledBinding: Binding<Bool> {
        preferenceBinding(\.isFocusModeToolbarFadeEnabled)
    }

    private func preferenceBinding(_ keyPath: ReferenceWritableKeyPath<IDEPreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { self.preferences[keyPath: keyPath] },
            set: { newValue in
                self.preferences[keyPath: keyPath] = newValue
                self.applyPreferencesToAllHosts()
                self.focusActiveEditor()
            }
        )
    }

    /// A preference changed. They are shared by every window, so this repaints the editors of all of
    /// them, not only this window's: the Settings view that calls it lives in one window.
    func applyPreferencesToAllHosts() {
        IDEWindowRegistry.shared.applyPreferencesToAllWindows(including: self)
    }

    /// Applies the preferences to the editors of this window.
    func applyPreferencesToOwnHosts() {
        for pane in workbench.panes {
            let host = host(for: pane.id)
            preferences.apply(to: host.textView, repaint: true)
            if let controller = host.intelligenceController {
                preferences.apply(to: controller)
                configureAnnotations(on: controller, for: pane.selectedDocument)
                controller.refreshInlayHints()
            }
            host.markdownPreviewController.options = preferences.markdownPreview.options
            host.markdownPreviewController.setSideBySide(preferences.markdownPreview.sideBySide)
        }
        applyCodeInsightPreferences()
        if let textView = adapter?.textView {
            updateStatus(from: textView)
        }
    }

    /// The Markdown preview's light/dark look follows the stored choice in this window's open panes.
    func applyMarkdownPreviewAppearanceToOwnHosts() {
        let appearance = IDEMarkdownPreviewAppearance.stored
        for pane in workbench.panes {
            editorHosts.peek(pane.id)?.markdownPreviewController.appearanceOverride = appearance
        }
    }

    func applyCodeInsightPreferences() {
        adapter?.contentRefreshDebounce = TimeInterval(preferences.autoreparseDelayMilliseconds) / 1_000
        javaSupport.applyCodeInsightPreferences(
            autoreparseDelay: .milliseconds(preferences.autoreparseDelayMilliseconds),
            suppressionStyle: preferences.javaSuppressWithComment ? .comment : .annotation,
            inspectionProfile: inspections.activeProfile,
            projectRoot: project.rootURL,
            testRoots: javaTestSourceRoots,
            importPolicy: preferences.javaImportPolicy,
            postfix: preferences.javaPostfix
        )
        // The Swift choices of the same profile; open editors analyse again only when they changed.
        if swiftSupport.inspectionResolver.update(profile: inspections.activeSwiftProfile, root: project.rootURL) {
            diagnostics.swiftInspectionPreferencesChanged()
        }
    }

    /// The editors paint their own background, which SwiftUI's tracking does not reach.
    func refreshUIColorScheme() {
        let chromeTheme = IDEAppearance.paletteChromeTheme
        for pane in workbench.panes {
            let host = host(for: pane.id)
            host.textView.backgroundColor = IDEAppearance.NSToken.editor
            host.layer?.backgroundColor = IDEAppearance.NSToken.editor.cgColor
            host.intelligenceController?.workspaceSearchTheme = chromeTheme
            host.intelligenceController?.popupTheme = chromeTheme
        }
        palette.applyChromeTheme(chromeTheme)
        // Blame tints are fixed colours chosen for the scheme.
        blame.representAll()
    }

    /// A Java inspection was switched or re-graded in Settings. Every window's analysis follows,
    /// without repainting any editor.
    func javaInspectionPreferencesChanged() {
        IDEWindowRegistry.shared.applyCodeInsightPreferencesToAllWindows(including: self)
    }

    /// The code-insight settings that live below the text views: how soon typing triggers a re-read
    /// of the document, and how Java's Suppress fixes silence a warning.
    /// Directories of the synced Gradle test source sets; files in them are tests for scoped
    /// inspection settings (without a model, a `src/test` path still counts).
    var javaTestSourceRoots: [URL] {
        (javaSupport.projectModel?.subprojects ?? []).flatMap(\.testSourceDirs)
    }

    /// The options the Swift inspections run with for the file at `url` under this window's active profile.
    func swiftInspectionOptions(for url: URL?) -> SwiftInspectionOptions {
        swiftSupport.inspectionResolver.options(for: url)
    }
}
