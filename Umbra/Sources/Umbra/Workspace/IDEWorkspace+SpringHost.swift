import Foundation

/// The window's side of `IDESpringController`.
extension IDEWorkspace: IDESpringHost {
    func showSpringSidebar() {
        sidebar.showSidebarTab(.spring)
    }

    /// The editor has moved to a declaration; Find Usages acts on the caret there.
    func findReferencesAtCaret() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = self.host(for: self.workbench.activePane.id).intelligenceController?.navigate(kind: .references)
        }
    }
}
