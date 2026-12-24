import AppKit
import Penumbra

/// Why closing could not just save a buffer and go on.
enum IDEClosePrompt: Equatable {
    /// A buffer with no file yet.
    case untitled
    /// Saving would overwrite a newer version on disk.
    case conflict(String)
    /// Writing the file failed.
    case failed(String)
}

enum IDEClosePromptChoice: Equatable {
    /// Name the file and save it (untitled buffers).
    case save
    /// Close and lose the unsaved changes.
    case discard
    case cancel
}

/// File ▸ Close Folder, when an editor still has unsaved changes.
enum IDEFolderCloseChoice: Equatable {
    /// Save what can be saved, then close. A file that cannot be saved asks on its own.
    case save
    /// Close the folder and drop the unsaved changes.
    case discard
    case cancel
}

/// Closing a tab saves what it holds first, as IntelliJ does. Only the user-facing closes (the tab's
/// ×, its context menu, ⌘W) go through here: closing a tab because its file was deleted, or a merge
/// tab applying itself, must never write a file, and `closeTab` still does not.
extension IDEWorkspace {
    func requestCloseActiveTab() {
        guard let document = workbench.activePane.selectedDocument else { return }
        requestClose([document.id], in: workbench.activePane)
    }

    func requestCloseTab(_ id: UUID, in paneID: UUID, saveProgress: (@Sendable (Int64, Int64) -> Void)? = nil) {
        guard let pane = workbench.layout.findPane(id: paneID) else { return }
        requestClose([id], in: pane, saveProgress: saveProgress)
    }

    func requestCloseOtherTabs(_ id: UUID, in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID) else { return }
        requestClose(pane.documents.map(\.id).filter { $0 != id }, in: pane)
    }

    func requestCloseTabsToRight(_ id: UUID, in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID),
              let index = pane.documents.firstIndex(where: { $0.id == id }) else { return }
        requestClose(pane.documents[(index + 1)...].map(\.id), in: pane)
    }

    func requestCloseAllTabs(in paneID: UUID) {
        guard let pane = workbench.layout.findPane(id: paneID) else { return }
        requestClose(pane.documents.map(\.id), in: pane)
    }

    /// Saves the unsaved documents among `ids` that this close would drop, then closes them all. A
    /// cancelled prompt closes nothing. With nothing unsaved it closes at once.
    private func requestClose(
        _ ids: [UUID],
        in pane: EditorPane,
        saveProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) {
        let paneID = pane.id
        let closing = pane.documents.filter { document in
            ids.contains(document.id) && !isOpenInAnotherPane(document, besides: paneID)
        }
        func closeAll() {
            guard let pane = workbench.layout.findPane(id: paneID) else { return }
            for id in ids where pane.documents.contains(where: { $0.id == id }) {
                closeTab(id, in: paneID)
            }
        }
        guard closing.contains(where: \.isDirty) else {
            closeAll()
            return
        }
        Task { @MainActor [self] in
            guard await saveForClosing(closing, progress: saveProgress) else { return }
            closeAll()
        }
    }

    private func isOpenInAnotherPane(_ document: WorkbenchDocument, besides paneID: UUID) -> Bool {
        workbench.panes.contains { $0.id != paneID && $0.documents.contains { $0.id == document.id } }
    }

    /// Writes each document, asking about the ones that cannot be written. Returns whether the
    /// close may go on: every document is saved then, or the user gave up its changes. One that is
    /// edited again while a later one is being written or asked about is written again.
    func saveForClosing(
    // swiftlint:disable:previous cyclomatic_complexity
        _ documents: [WorkbenchDocument],
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async -> Bool {
        var settled = Set<UUID>()
        while let document = documents.first(where: { $0.isDirty && !settled.contains($0.id) }) {
            let outcome = await saveDocument(document, reason: .closingTab, progress: progress)
            let prompt: IDEClosePrompt
            switch outcome {
            case .saved where document.isDirty:
                prompt = .failed("The document changed during the save and still has unsaved edits.")
            case .saved:
                continue
            case .clean:
                // Nothing a save would write (a decompiled class): asking again changes nothing.
                settled.insert(document.id)
                continue
            case .skippedUntitled:
                prompt = .untitled
            case .conflict:
                prompt = .conflict("The file changed on disk, and saving would replace the newer version.")
            case .failed(let message):
                prompt = .failed(message)
            }
            switch closePromptResolver(document, prompt) {
            case .save:
                guard await saveDocument(document, reason: .explicit) == .saved, !document.isDirty else { return false }
            case .discard:
                settled.insert(document.id)
            case .cancel:
                return false
            }
        }
        return true
    }

    static func askAboutClosing(_ document: WorkbenchDocument, _ prompt: IDEClosePrompt) -> IDEClosePromptChoice {
        switch prompt {
        case .untitled:
            var alert = IDEAlert.choice(
                "Save changes to “\(document.displayName)”?",
                detail: "Your changes will be lost if you don't save them.",
                buttons: [.init(title: "Save…"), .init(title: "Don't Save", isDestructive: true), .init(title: "Cancel")])
            switch alert.runModal() {
            case 0: return .save
            case 1: return .discard
            default: return .cancel
            }
        case .conflict(let reason):
            var alert = IDEAlert.choice(
                "Save changes to “\(document.displayName)”?",
                detail: "\(reason)\nOverwrite keeps your edits; Don't Save closes and loses them.",
                buttons: [.init(title: "Overwrite"), .init(title: "Don't Save", isDestructive: true), .init(title: "Cancel")])
            switch alert.runModal() {
            case 0: return .save
            case 1: return .discard
            default: return .cancel
            }
        case .failed(let reason):
            var alert = IDEAlert.choice(
                "“\(document.displayName)” could not be saved.",
                detail: "\(reason)\nTry saving again, or close and lose the unsaved changes.",
                buttons: [.init(title: "Try Again"), .init(title: "Close Anyway", isDestructive: true), .init(title: "Cancel")])
            switch alert.runModal() {
            case 0: return .save
            case 1: return .discard
            default: return .cancel
            }
        }
    }

    static func askAboutClosingFolder(_ informativeText: String) -> IDEFolderCloseChoice {
        var alert = IDEAlert.choice(
            "Close the open folder?", detail: informativeText,
            buttons: [.init(title: "Save"), .init(title: "Don't Save", isDestructive: true), .init(title: "Cancel")])
        switch alert.runModal() {
        case 0: return .save
        case 1: return .discard
        default: return .cancel
        }
    }
}
