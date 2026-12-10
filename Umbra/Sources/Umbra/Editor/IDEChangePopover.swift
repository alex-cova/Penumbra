import AppKit
import Penumbra
import SwiftUI

/// What a hunk's popover can do. A nil action is not offered; `stageDisabledReason` explains a Stage that is shown
/// but cannot run now.
struct IDEChangePopoverActions {
    var rollback: (() -> Void)?
    var stage: (() -> Void)?
    var stageDisabledReason: String?
    var showDiff: () -> Void
    var copyOldText: (() -> Void)?
    var previous: () -> Void
    var next: () -> Void
}

/// The popover a click on the change stripe opens, like IntelliJ's: what the last commit had there, and what to do
/// about the change: step to the next one, roll it back, stage it, see it in the diff, copy the old text.
@MainActor
final class IDEChangePopoverPresenter: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?

    func present(
        change: GutterChange, hunk: IDEChangeHunk?, isNewFile: Bool, actions: IDEChangePopoverActions, click: GutterChangeClick
    ) {
        close()
        let view = IDEChangePopoverView(change: change, hunk: hunk, isNewFile: isNewFile, actions: actions) { [weak self] in
            self?.close()
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: view.preferredColorScheme(IDEAppearance.preferredColorScheme))
        self.popover = popover
        popover.show(relativeTo: click.rect, of: click.anchorView, preferredEdge: .maxX)
    }

    func close() {
        popover?.close()
        popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
    }
}

struct IDEChangePopoverView: View {
    let change: GutterChange
    let hunk: IDEChangeHunk?
    let isNewFile: Bool
    let actions: IDEChangePopoverActions
    let dismiss: () -> Void

    private var title: String {
        if isNewFile {
            return "New file: not committed yet"
        }
        switch change.kind {
        case .added:
            return change.lineCount == 1 ? "Added 1 line" : "Added \(change.lineCount) lines"
        case .modified:
            return change.lineCount == 1 ? "Modified 1 line" : "Modified \(change.lineCount) lines"
        case .deleted:
            return change.deletedLineCount == 1 ? "1 line deleted" : "\(change.deletedLineCount) lines deleted"
        }
    }

    private var tint: Color {
        switch change.kind {
        case .added:
            IDEAppearance.ColorToken.gitAdded
        case .modified:
            IDEAppearance.ColorToken.gitModified
        case .deleted:
            IDEAppearance.ColorToken.error
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(title)
                    .font(IDEAppearance.Typography.sectionHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer(minLength: IDEAppearance.Spacing.md)
                toolbar
            }
            if let hunk, !hunk.oldText.isEmpty {
                Text("In the last commit")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                ScrollView([.vertical, .horizontal]) {
                    Text(hunk.oldTextPreview())
                        .font(IDEAppearance.Typography.monoSmall)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(IDEAppearance.Spacing.snug)
                }
                .frame(maxHeight: 200)
                .background(IDEAppearance.ColorToken.error.opacity(0.10), in: RoundedRectangle(cornerRadius: IDEAppearance.Radius.control))
                .accessibilityLabel("Text in the last commit")
            } else if !isNewFile, change.kind == .added {
                Text("These lines are not in the last commit.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
        .padding(IDEAppearance.Spacing.md)
        .frame(minWidth: 300, maxWidth: 560)
    }

    private var toolbar: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            IDEIconButton(systemImage: "chevron.up", help: "Previous Change") { run(actions.previous) }
            IDEIconButton(systemImage: "chevron.down", help: "Next Change") { run(actions.next) }
            if let rollback = actions.rollback {
                IDEIconButton(systemImage: "arrow.uturn.backward", help: "Roll Back This Change") { run(rollback) }
            }
            if actions.stage != nil || actions.stageDisabledReason != nil {
                IDEIconButton(
                    systemImage: "plus.circle", help: actions.stageDisabledReason ?? "Stage This Change",
                    isDisabled: actions.stage == nil
                ) { if let stage = actions.stage { run(stage) } }
            }
            IDEIconButton(systemImage: "rectangle.split.2x1", help: "Show Diff") { run(actions.showDiff) }
            if let copy = actions.copyOldText {
                IDEIconButton(systemImage: "doc.on.doc", help: "Copy the Old Text") { run(copy) }
            }
        }
        .ideIconButtonSize(.compact)
    }

    private func run(_ action: () -> Void) {
        dismiss()
        action()
    }
}
