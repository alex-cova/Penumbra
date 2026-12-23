import AppKit
import EditorIntelligence
import Foundation
import OSLog
import Penumbra

/// Building one pane's editor host: the callbacks, intelligence controller and gutters a host is
/// wired to. `IDEEditorHostRegistry` asks for it through `makeHost`.
extension IDEWorkspace {
    func makeHost(paneID: UUID) -> IDEEditorPaneHost {
        let pane = workbench.layout.findPane(id: paneID) ?? EditorPane(id: paneID)
        let host = IDEEditorPaneHost(pane: pane, preferences: preferences)
        host.textView.onMetalRenderingFailure = { [weak self] reason in
            Logger(subsystem: "com.umbra.editor", category: "metal").notice("Metal disabled: \(reason, privacy: .public)")
            self?.presentMetalFailureOnce(reason: reason)
        }
        host.onActivated = { [weak self] in
            self?.activatePane(paneID)
        }
        host.intelligenceController = intelligenceServices.makeController(
            textView: host.textView,
            adapter: adapter,
            workspace: workspaceBridge.workspace
        )
        host.intelligenceController?.inlayHintsEnabled = false
        host.intelligenceController?.onCodeVisionClick = { [weak self, weak host] entry, offset in
            guard let self, let host else {
                return
            }
            self.intelligenceServices.jdkConfigurationHints.handle(entry, at: offset, in: host.textView, workspace: self)
        }
        // A bound key that no layer handled is swallowed (it must not become text); say so rather
        // than let it vanish (F28). It cannot tell "no handler" from "nothing to do here", so the
        // wording fits both.
        host.textView.onUnhandledKeymapAction = { [weak controller = host.intelligenceController] action in
            controller?.showHint("\(action.title): nothing to do here")
        }
        // After snippets, extra carets and completion have had Escape, Find in Files takes the
        // keyboard back if the drawer is still open from opening a hit.
        host.textView.onUnhandledEscape = { [weak self] in
            self?.handleEditorEscape() ?? false
        }
        wireIntelligenceCallbacks(host, paneID: paneID)
        wirePreviewCallbacks(host)
        // Find in Files (⌘⇧F) gets Umbra's own bottom panel rather than the built-in palette
        // mode; Go to Line needs no host wiring at all — `CommandPaletteController` handles
        // `.goToLine` natively.
        wireSearchCallbacks(host)
        wireRefactoringCallbacks(host)
        palette.shared(for: host.textView)
        preferences.apply(to: host.textView)
        if let controller = host.intelligenceController {
            preferences.apply(to: controller)
        }
        // Vim's Escape in insert mode closes the completion popup before leaving insert mode.
        let vim = IDEVimController.attach(to: host.textView)
        vim.dismissPopup = { [weak controller = host.intelligenceController] in
            guard let controller, controller.isShowingCompletion else { return false }
            controller.dismissCompletion()
            return true
        }
        vim.isPopupVisible = { [weak controller = host.intelligenceController] in
            controller?.isShowingCompletion ?? false
        }
        // The pane's editor shows each of its tabs in turn: Vim keeps marks per document.
        vim.document = { [weak self] in
            guard let document = self?.workbench.layout.findPane(id: paneID)?.selectedDocument else { return nil }
            return (document.id, document.url?.standardizedFileURL.path)
        }
        applyCodeInsightPreferences()
        return host
    }
}
