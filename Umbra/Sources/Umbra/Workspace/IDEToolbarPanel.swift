import SwiftUI

/// The window's titlebar row, drawn on the window frame above the floating panels. Leading: the
/// traffic-light gutter (`Spacing.trafficLightsInset`, reserved only here), the left / bottom /
/// right panel toggles. Center: the project name and git branch. Trailing: document actions
/// (build, run, preview) and the global ones (Go to File, Actions, Settings). The two sides share
/// the width equally so the title stays centered in the window. The path-and-symbol breadcrumb
/// lives in the status bar.
struct IDEToolbarPanel: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEToolbarPanel")
        Group {
            if workspace.mode.isAIMode {
                IDEAIToolbarRow()
            } else if workspace.mode.isTerminalMode {
                IDETerminalModeToolbarRow()
            } else {
                IDEToolbarEditorRow()
            }
        }
        .modifier(IDEInactiveWindowDimming())
    }
}

/// The titlebar's contents step back while another window is in front, as a system titlebar's do. The row
/// draws its own title and buttons, so AppKit greys only the traffic lights beside them.
private struct IDEInactiveWindowDimming: ViewModifier {
    @Environment(\.controlActiveState) private var controlActiveState

    func body(content: Content) -> some View {
        content.opacity(controlActiveState == .inactive ? IDEAppearance.Opacity.dimmed : 1)
    }
}

#Preview {
    IDEToolbarPanel()
        .environment({
            let workspace = IDEWorkspace()
            let paneID = UUID()
            workspace.tabs.rowsByPane = [
                paneID: [
                    IDETabRow(id: UUID(), title: "Editor.swift", isDirty: true, isSelected: true)
                ]
            ]
            return workspace
        }())
        .frame(width: 720, height: IDEAppearance.Spacing.titlebarMinHeight)
        .preferredColorScheme(IDEAppearance.preferredColorScheme)
}
