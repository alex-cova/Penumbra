import Penumbra
import SwiftUI

/// The strip above a text tab whose file changed or went away on disk. Same look and words as the
/// hex tab's banner.
struct IDEExternalChangeBanner: View {
    @Environment(IDEWorkspace.self) private var workspace
    let paneID: UUID

    var body: some View {
        // Reading the tab rows re-renders this when the pane's selection changes.
        let selectedID = workspace.tabs.rowsByPane[paneID]?.first(where: \.isSelected)?.id
        let document = workspace.workbench.layout.findPane(id: paneID)?.documents.first { $0.id == selectedID }
        if let document {
            switch workspace.externalChangeState(of: document) {
            case .none:
                EmptyView()
            case .changedOnDisk:
                IDEExternalChangeStrip(kind: .changed) {
                    Button("Reload") { workspace.reloadFromBanner(document) }
                        .help("Replace the text in this tab with the file on disk")
                    Button("Keep Mine") { workspace.keepMineFromBanner(document) }
                        .help("Keep the text in this tab. Saving it replaces the file on disk")
                    Button("Compare") { workspace.compareWithDisk(document) }
                        .help("Show what differs between this tab and the file on disk")
                }
            case .deletedOnDisk:
                IDEExternalChangeStrip(kind: .deleted) {
                    Button("Close Tab") { workspace.closeDeleted(document) }
                        .help("Close this tab. The file is already gone")
                    Button("Keep Editing") { workspace.keepEditingDeleted(document) }
                        .help("Keep the text in this tab as unsaved changes. Saving it creates the file again")
                }
            }
        }
    }
}

/// The strip itself, shared by the text and hex tabs. The icon differs as well as the colour, so a deleted
/// file is told apart without colour.
struct IDEExternalChangeStrip<Actions: View>: View {
    enum Kind {
        case changed, deleted
    }

    let kind: Kind
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Label {
                Text(kind == .deleted ? "Deleted on disk" : "Changed on disk")
            } icon: {
                Image(systemName: kind == .deleted ? "xmark.octagon" : "exclamationmark.triangle").foregroundStyle(tint)
            }
            actions
            Spacer()
        }
        .font(IDEAppearance.Typography.caption)
        .padding(IDEAppearance.Spacing.snug)
        .background(tint.opacity(IDEAppearance.Opacity.tintWash))
    }

    private var tint: Color {
        kind == .deleted ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.warning
    }
}
