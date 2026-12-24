import SwiftUI

/// The Debug window's Console tab: Clear, the program's output, and an optional line under it.
///
/// A view of its own because it reads the log, which changes with every line the program prints:
/// the debugger's toolbar, frames and variables must not be rebuilt for output.
struct IDEDebugConsolePane: View {
    @Environment(IDEWorkspace.self) private var workspace
    let console: IDEDebugConsoleLog
    var footnote: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Clear") { console.reset() }
                    .buttonStyle(.plain)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .disabled(console.isEmpty)
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.xxs)
            if console.isEmpty {
                Text("The program's output appears here while it runs under the debugger.")
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                IDEDebugConsoleView(
                    log: console,
                    fontName: workspace.preferences.fontName,
                    fontSize: workspace.preferences.fontSize
                )
            }
            if let footnote {
                Divider()
                Text(footnote)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, IDEAppearance.Spacing.sm)
                    .padding(.vertical, 3)
            }
        }
        .onAppear { console.markRead() }
        .onChange(of: console.revision) { console.markRead() }
    }
}

/// The dot on the Console tab while output nobody has seen is waiting.
struct IDEDebugConsoleUnreadDot: View {
    let console: IDEDebugConsoleLog

    var body: some View {
        if console.hasUnread {
            Circle()
                .fill(IDEAppearance.ColorToken.accent)
                .frame(width: 6, height: 6)
                .accessibilityLabel("New output")
        }
    }
}
