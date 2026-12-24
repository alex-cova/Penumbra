import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// The callbacks each editor host is wired with: intelligence, previews, search and refactoring.
extension IDEWorkspace {

    func wireAdapter() {
        adapter = PenumbraWorkbenchEditorAdapter(workbench: workbench, debounceTimer: debounceTimer)
        adapter.forwardingDelegate = self
        adapter.onOpenHistoryEntry = { [weak self] entry in
            self?.openHistoryEntry(entry) ?? false
        }
    }

    /// Wires a host's intelligence controller: settings, navigation, hover, search
    /// progress, and the editor context menu.
    func wireIntelligenceCallbacks(_ host: IDEEditorPaneHost, paneID: UUID) {
        host.intelligenceController?.onOpenInlineCompletionSettings = { [weak self] in
            self?.showSettings()
        }
        host.intelligenceController?.onOpenLocationInOtherDocument = { [weak self] location in
            self?.openNavigationLocation(location) ?? false
        }
        host.intelligenceController?.onPresentNavigationChoices = { [weak self] kind, locations in
            self?.presentNavigationChoices(locations, kind: kind)
        }
        host.intelligenceController?.onHoverAction = { [weak self] action in
            self?.handleHoverAction(action)
        }
        host.intelligenceController?.onNavigationSearchStarted = { [weak self] kind, cancel in
            guard kind == .references, let self else {
                return
            }
            self.usages.beginSearch(cancel: cancel)
            self.bottomTabs.showAndFocus(.usages)
        }
        host.intelligenceController?.onNavigationSearchFinished = { [weak self] kind in
            guard kind == .references else {
                return
            }
            self?.usages.finishSearch()
        }
        // `host` must be weak: it owns the text view that stores this closure.
        host.textView.contextMenuItemsProvider = { [weak self, weak host] context in
            guard let self, let host else {
                return []
            }
            let url = self.workbench.layout.findPane(id: paneID)?.selectedDocument?.url
            return self.inlayHintContextMenuItems(context.inlayHint, controller: host.intelligenceController)
                + self.editorContextMenuItems(context: context, paneID: paneID, url: url)
                + self.copyReferenceContextMenuItems(context: context, paneID: paneID, url: url)
                + self.diffContextMenuItems(url: url)
                + self.diagrams.contextMenuItems(url: url)
                + self.inspectionContextMenuItems(url: url)
                + self.formatDocumentContextMenuItems(textView: host.textView, paneID: paneID)
                + self.agentEntry.contextMenuItems(context: context, textView: host.textView, url: url)
                + self.textToolsContextMenuItems(context: context, textView: host.textView)
                + self.localHistoryContextMenuItems(url: url)
        }
    }

    /// Wires a host's preview surfaces: Markdown (with appearance and layout), CSV,
    /// HTTP actions, problem navigation, Select In, and the inlay-hint toggle.
    func wirePreviewCallbacks(_ host: IDEEditorPaneHost) {
        host.wireMarkdownPreview { [weak self, weak host] in
            guard let self, let host else {
                return
            }
            self.previews.noteVisibility(of: host)
        }
        host.markdownPreviewController.showsAppearanceToggle = true
        host.markdownPreviewController.showsSideBySideToggle = true
        host.markdownPreviewController.appearanceOverride = IDEMarkdownPreviewAppearance.stored
        host.markdownPreviewController.options = preferences.markdownPreview.options
        host.markdownPreviewController.setSideBySide(preferences.markdownPreview.sideBySide)
        host.markdownPreviewController.onSideBySideChange = { [weak self, weak host] sideBySide in
            guard let self, let host else {
                return
            }
            // The preview's own alongside button flips the mode; remember it so the play
            // button, the View menu and new panes follow. Writing back the same value is
            // a no-op downstream: the controllers already show it.
            if self.preferences.markdownPreview.sideBySide != sideBySide {
                self.preferences.markdownPreview.sideBySide = sideBySide
            }
            self.previews.noteVisibility(of: host)
        }
        host.markdownPreviewController.onAppearanceOverrideChange = { [weak self] appearance in
            IDEMarkdownPreviewAppearance.stored = appearance
            // Settings ▸ Markdown ▸ Appearance shows the same choice.
            IDEPreferences.shared.markdownPreviewAppearance = appearance
            guard let self else {
                return
            }
            IDEWindowRegistry.shared.applyMarkdownPreviewAppearanceToAllWindows(including: self)
        }
        host.onCSVTableClosed = { [weak self, weak host] in
            guard let self, let host else {
                return
            }
            self.previews.noteVisibility(of: host)
        }
        host.wireHTTPActions { [weak self] in
            self?.sendActiveHTTPRequest()
        }
        host.wireProblemNavigation { [weak self] forward in
            self?.goToProblem(forward: forward)
        }
        host.wireSelectIn { [weak self] in
            self?.showSelectIn()
        }
        host.wireInlayHintToggle { [weak self] in
            self?.toggleInlayHints()
        }
    }

    /// Wires a host's search entry points (Find in Files, type/method/call hierarchies)
    /// and code actions (commands, diagnostic titles).
    func wireSearchCallbacks(_ host: IDEEditorPaneHost) {
        host.intelligenceController?.onRequestProjectSearch = { [weak self] in
            self?.showFindInFiles()
            return true
        }
        host.intelligenceController?.onRequestTypeHierarchy = { [weak self] in
            self?.hierarchies.showTypeHierarchy() ?? false
        }
        host.intelligenceController?.onRequestMethodHierarchy = { [weak self] in
            self?.hierarchies.showMethodHierarchy() ?? false
        }
        host.intelligenceController?.onRequestCallHierarchy = { [weak self] in
            self?.hierarchies.showCallHierarchy() ?? false
        }
        host.intelligenceController?.onCodeActionCommand = { [weak self] command in
            self?.inspectionCommands.performCodeActionCommand(command)
        }
        host.intelligenceController?.diagnosticTitleProvider = { source, code in
            IDEInspectionController.diagnosticTitle(source: source, code: code)
        }
    }

    /// Wires a host's refactorings, breadcrumbs and diagnostics.
    func wireRefactoringCallbacks(_ host: IDEEditorPaneHost) {
        refactorings.wire(host)
        host.intelligenceController?.onBreadcrumbsUpdated = { [weak self] segments in
            self?.structure.applySymbolBreadcrumbs(segments)
        }
        host.intelligenceController?.onDiagnosticsUpdated = { [weak self] report in
            self?.diagnostics.applyEditorReport(report)
        }
    }
}
