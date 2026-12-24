import SwiftUI

/// A conflicted file in the Changes list: double-click opens the merge tool; the buttons take one
/// side without opening it.
struct IDEConflictRow: View {
    let change: IDEGitChange
    var isSelected = false
    var showsFocus = false
    var onSelect: (() -> Void)?
    let onMerge: () -> Void
    let onTakeYours: () -> Void
    let onTakeTheirs: () -> Void
    let onOpenFile: () -> Void

    private var kind: IDEGitConflictKind { IDEGitConflictKind(indexCode: change.indexCode, worktreeCode: change.worktreeCode) }

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(IDEAppearance.ColorToken.row(\.gitConflict, isSelected: isSelected))
                .accessibilityHidden(true)
            Text((change.relativePath as NSString).lastPathComponent)
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.row(\.gitConflict, isSelected: isSelected))
                .lineLimit(1)
                .accessibilityHidden(true)
            Text((change.relativePath as NSString).deletingLastPathComponent)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
                .lineLimit(1)
                .truncationMode(.head)
                .accessibilityHidden(true)
            if let summary = kind.summary {
                Text(summary)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.row(\.gitConflict, isSelected: isSelected))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if kind.canMerge {
                Button("Merge…", action: onMerge)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Button(kind.yoursLabel, action: onTakeYours)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                if !kind.hasOneAnswer {
                    Button(kind.theirsLabel, action: onTakeTheirs)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, 3)
        .background(IDERowFill(isSelected: isSelected))
        .gitRowFocusStroke(isOn: showsFocus)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onTapGesture(count: 2) { if kind.canMerge { onMerge() } }
        .onTapGesture { onSelect?() }
        .accessibilityAction { onSelect?() }
        .contextMenu {
            if kind.canMerge {
                Button("Merge…", action: onMerge)
                Divider()
            }
            Button(kind.yoursLabel, action: onTakeYours)
            if !kind.hasOneAnswer { Button(kind.theirsLabel, action: onTakeTheirs) }
            Divider()
            Button("Open File", action: onOpenFile)
        }
    }

    private var spokenLabel: String {
        let base = change.presentation(in: .conflict).accessibilityLabel(path: change.relativePath, section: .conflict)
        return kind.summary.map { "\(base), \($0)" } ?? base
    }
}
