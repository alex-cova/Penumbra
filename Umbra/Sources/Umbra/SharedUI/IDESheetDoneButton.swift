import SwiftUI

/// The one button of a sheet that only shows something. A sheet closes on Escape only when one of its
/// buttons has that shortcut, and a button holds one shortcut, so Return and Escape need two.
struct IDESheetDoneButton: View {
    let dismiss: () -> Void

    var body: some View {
        Button("Done", action: dismiss)
            .keyboardShortcut(.defaultAction)
            .background {
                Button("Done", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.plain)
                    .focusable(false)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
    }
}
