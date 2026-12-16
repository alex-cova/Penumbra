import SwiftUI

/// A removable capsule in the profiler header: a baseline, a time range, a what-if or a hidden
/// class. The close button has a text label (hidden visually) so VoiceOver can name what it removes.
struct IDEProfilerChip<Content: View>: View {
    var systemImage: String?
    let fill: Color
    /// What the close button does, in words: its tooltip and its VoiceOver label.
    let removeLabel: String
    let onRemove: () -> Void
    let content: Content

    init(
        systemImage: String? = nil, fill: Color, removeLabel: String, onRemove: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.systemImage = systemImage
        self.fill = fill
        self.removeLabel = removeLabel
        self.onRemove = onRemove
        self.content = content()
    }

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            if let systemImage {
                Image(systemName: systemImage).accessibilityHidden(true)
            }
            content
            Button(removeLabel, systemImage: "xmark.circle.fill", action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .help(removeLabel)
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.tight)
        .background(fill, in: .capsule)
    }
}

#Preview {
    HStack {
        IDEProfilerChip(
            systemImage: "clock", fill: IDEAppearance.ColorToken.accent.opacity(IDEAppearance.Opacity.tintWash),
            removeLabel: "Show the whole recording", onRemove: {},
            content: {
                Text("0:12 - 0:48").font(IDEAppearance.Typography.caption)
            })
        IDEProfilerChip(
            fill: IDEAppearance.ColorToken.muted.opacity(IDEAppearance.Opacity.tintWash),
            removeLabel: "Remove this filter", onRemove: {},
            content: {
                Text("Focus on Thread.run").font(IDEAppearance.Typography.caption)
            })
    }
    .padding()
}
