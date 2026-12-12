import AppKit
import Penumbra
import SwiftUI

/// The Refactor menu: Rename works in any language that has a rename provider; the rest are the
/// refactorings the active language contributes (Java's extract, inline and move, Swift's).
struct IDERefactorMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Button("Rename…", action: { workspace?.refactorings.perform(.rename) })
            .disabled(workspace == nil)
        IDEMenuContributions(menu: .refactor, ref: ref)
    }
}
