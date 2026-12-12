import AppKit
import Penumbra
import UniformTypeIdentifiers

/// What the file previews ask of the window.
@MainActor
protocol IDEPreviewHost: AnyObject {
    /// The active pane's editor, if it has been made.
    var activePaneHost: IDEEditorPaneHost? { get }
    var statusLanguage: String { get }
    var activeDocumentName: String? { get }
    var preferences: IDEPreferences { get }
    var notifications: IDENotificationCenter { get }
    /// Shows or hides the SwiftUI canvas, which is a Swift file's preview.
    func toggleSwiftUIPreview()
    /// Runs the active editor's Markdown preview toggle.
    func performMarkdownPreviewToggle()
    func focusActiveEditor()
}

/// The previews that stand in for or beside the editor (Markdown, JSON diagram, CSV table): which
/// one the titlebar shows as on, the Markdown toggles and the PDF export.
@MainActor @Observable
final class IDEPreviewController {
    weak var host: (any IDEPreviewHost)?

    var isMarkdownVisible = false
    /// The visible Markdown preview is showing alongside the editor rather than covering it.
    var isMarkdownSideBySide = false
    var isJSONDiagramVisible = false
    var isCSVTableVisible = false

    func attach(host: any IDEPreviewHost) {
        self.host = host
    }

    /// Takes the titlebar's state from the editor now in front; nil (no editor yet) shows nothing on.
    func sync(with paneHost: IDEEditorPaneHost?) {
        let markdown = paneHost?.markdownPreviewController
        isMarkdownVisible = markdown?.isVisible ?? false
        isMarkdownSideBySide = (markdown?.isVisible ?? false) && (markdown?.isSideBySide ?? false)
        isJSONDiagramVisible = paneHost?.isJSONDiagramVisible ?? false
        isCSVTableVisible = paneHost?.isCSVTableVisible ?? false
    }

    /// The play button changed on `paneHost`. Updates the titlebar and moves the keyboard to the
    /// diagram or table, or back to the editor.
    func noteVisibility(of paneHost: IDEEditorPaneHost) {
        guard let host, host.activePaneHost === paneHost else {
            return
        }
        sync(with: paneHost)
        if paneHost.isJSONDiagramVisible {
            paneHost.diagramViewer.focus()
        } else if paneHost.isCSVTableVisible {
            paneHost.csvTableView.focus()
        } else {
            host.focusActiveEditor()
        }
    }

    // MARK: - Markdown

    func toggleMarkdown() {
        guard let host else { return }
        // The titlebar button and ⌘B are the file's preview: a Swift file's is the SwiftUI canvas.
        if host.statusLanguage == "swift" {
            host.toggleSwiftUIPreview()
            return
        }
        // A hidden preview opens in the Settings ▸ Markdown layout, so the play button
        // follows the "show alongside" choice without a second step.
        if let paneHost = host.activePaneHost, !paneHost.markdownPreviewController.isVisible {
            paneHost.markdownPreviewController.setSideBySide(host.preferences.markdownPreview.sideBySide)
        }
        host.performMarkdownPreviewToggle()
    }

    /// Shows the preview alongside the editor (switching a cover preview over without hiding),
    /// or switches an alongside preview back to covering. The play button hides either way.
    func toggleMarkdownSideBySide() {
        guard let host,
              MarkdownPreviewController.isPreviewableLanguage(host.statusLanguage.isEmpty ? nil : host.statusLanguage),
              let paneHost = host.activePaneHost else {
            return
        }
        let controller = paneHost.markdownPreviewController
        if controller.isVisible {
            // Staying visible keeps the caret and focus where they are; only the layout flips.
            host.preferences.markdownPreview.sideBySide = !controller.isSideBySide
        } else {
            host.preferences.markdownPreview.sideBySide = true
            controller.setSideBySide(true)
            host.performMarkdownPreviewToggle()
        }
    }

    /// Exports the currently visible markdown preview to a PDF the user picks a location for.
    /// The PDF is always light (white page, dark text), whatever the editor theme. No-op when the
    /// preview isn't shown (there's nothing rendered to export yet).
    func exportMarkdownToPDF() {
        guard let paneHost = host?.activePaneHost,
              paneHost.markdownPreviewController.isVisible,
              let documentName = host?.activeDocumentName else { return }
        let controller = paneHost.markdownPreviewController
        let name = (documentName as NSString).deletingPathExtension

        // The light diagrams are rendered before the panel opens; cached ones make this immediate.
        Task { @MainActor [weak self] in
            guard let data = await controller.exportPDFData() else {
                return
            }

            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = name

            panel.begin { [weak self] response in
                guard response == .OK, let url = panel.url else {
                    return
                }
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    self?.host?.notifications.post(
                        "Could not save PDF",
                        detail: error.localizedDescription,
                        severity: .error
                    )
                    return
                }
                let folder = url.deletingLastPathComponent().lastPathComponent
                self?.host?.notifications.post(
                    "PDF saved",
                    detail: "\(url.lastPathComponent) in \(folder)",
                    severity: .success,
                    action: .revealInFinder(url.path)
                )
            }
        }
    }
}
