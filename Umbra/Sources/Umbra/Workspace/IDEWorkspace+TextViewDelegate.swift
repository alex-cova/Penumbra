import AppKit
import EditorIntelligence
import Penumbra
import SwiftUI

extension IDEWorkspace: TextViewDelegate {
    public func textViewDidChangeSelection(_ textView: TextView) {
        updateStatus(from: textView)
        structure.noteCaretMoved(in: textView)
    }

    public func textView(_ textView: TextView, didChangeContent change: TextContentChange) {
        languageSettle.noteContentChange(change)
        guard editorHosts.hostedPaneIDs.count > 1 else { return }
        pendingMirrorChanges[ObjectIdentifier(textView), default: []].append(change)
    }

    public func textViewDidChange(_ textView: TextView) {
        languageSettle.schedule(for: textView, delay: settleDelay, settle: documentSettle, languages: languages)
        mirrorEdits(from: textView)
        if let pane = workbench.panes.first(where: { editorHosts.peek($0.id)?.textView === textView }) {
            editorHosts.peek(pane.id)?.intelligenceController?.setTransientDiagnostic(nil)
            editorHosts.peek(pane.id)?.noteJSONDiagramEdited()
            editorHosts.peek(pane.id)?.noteCSVTableEdited()
        }
        scheduleSemanticHighlighting(forEditedTextView: textView)
        noteCoverageEdit(in: textView)
        refreshJavaRunAvailability(from: textView)
        structure.noteEdited()
        recents.recordEdited()
        // The tab dot and window chrome do not change on the second character. Rebuilding every
        // tab row here re-renders the SwiftUI shell, which lays the editor out again.
        noteActiveDocumentEdited()
        autosave.noteEdit()
        recoveryJournal.noteEdit()
        changeMarkers.refresh(textView: textView, url: textView.documentURL, git: gitStatus)
        if let url = textView.documentURL { noteMultiBufferSourcesChanged([url]) }
    }

    public func textView(
        _ textView: TextView,
        didChangeDistractionFreeChromeVisibility isVisible: Bool,
        transitionDuration: TimeInterval
    ) {
        IDEAppearance.Motion.animate(isVisible ? .spring(duration: transitionDuration, bounce: 0.1) : .easeOut(duration: transitionDuration)) {
            chromeOpacity = isVisible ? 1 : 0
        }
    }
}
