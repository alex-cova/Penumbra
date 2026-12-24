import AppKit
import Penumbra
import SwiftUI

/// The Build menu. It holds what the languages and project systems contribute (Java's Build Project and
/// the Gradle and Maven reloads, Swift's scheme and SwiftPM targets); with none of them it says so.
struct IDEBuildMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored.
    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        if workspace?.menuContributions(for: .build).isEmpty ?? true {
            Button("Nothing to Build in This Folder") {}
                .disabled(true)
        } else {
            IDEMenuContributions(menu: .build, ref: ref, leadingDivider: false)
        }
    }
}
