import Penumbra
import SwiftUI

// swiftlint:disable file_length

struct IDEStatusBarPanel: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEStatusBarPanel")
        HStack(spacing: IDEAppearance.Spacing.sm) {
            IDEStatusBarBreadcrumb()
            // Takes whatever the row has left, so the trailing items never truncate.
            .layoutPriority(-1)
            Spacer(minLength: IDEAppearance.Spacing.md)
            IDEVimStatusLabel()
            moduleItems(.leading)
            problemsStatus
            if workspace.hasOpenDocuments {
                IDEStatusPositionLabel()
                IDEStatusSeparator()
            }
            moduleItems(.trailing)
            if workspace.hasOpenDocuments {
                syntaxPicker
                IDEStatusSeparator()
                encodingPicker
                lineEndingPicker
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(height: IDEAppearance.Spacing.statusBarHeight)
        .background(IDEAppearance.ColorToken.window)
        .focusable(false)
    }

    /// Sublime-style clickable syntax name for untitled or extensionless files. Known file types
    /// (e.g. `.java`) show a read-only label instead.
    @ViewBuilder
    private var syntaxPicker: some View {
        let label = Text(
            IDELanguageSupport.displayName(
                forIdentifier: workspace.statusLanguage.isEmpty ? nil : workspace.statusLanguage
            )
        )
        .font(IDEAppearance.Typography.monoSmall)
        .foregroundStyle(IDEAppearance.ColorToken.muted)

        if workspace.canChangeActiveLanguage {
            Menu {
                ForEach(IDELanguageSupport.selectableSyntaxes) { option in
                    Button(option.displayName) {
                        workspace.setLanguage(identifier: option.id)
                    }
                }
            } label: {
                label
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .modifier(IDEStatusItemHover())
        } else {
            label
                .fixedSize()
        }
    }

    /// The file's encoding. Clicking it reads the file again in another encoding ("Reopen") or
    /// converts the file as it is saved ("Save with Encoding").
    @ViewBuilder
    private var encodingPicker: some View {
        let current = workspace.statusEncoding
        let label = Text(current.shortName)
            .font(IDEAppearance.Typography.monoSmall)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
        if workspace.canChangeActiveEncoding {
            Menu {
                Menu("Reopen with Encoding") {
                    ForEach(TextFileEncoding.all) { encoding in
                        Toggle(encoding.displayName, isOn: Binding(
                            get: { encoding == current },
                            set: { _ in workspace.reopenActiveDocument(with: encoding) }
                        ))
                    }
                }
                .disabled(!workspace.canReopenActiveWithEncoding)
                Menu("Save with Encoding") {
                    ForEach(TextFileEncoding.all) { encoding in
                        Toggle(encoding.displayName, isOn: Binding(
                            get: { encoding == current },
                            set: { _ in Task { await workspace.saveActiveDocument(with: encoding) } }
                        ))
                    }
                }
            } label: {
                label
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .modifier(IDEStatusItemHover())
            .help("Change the file encoding")
            .accessibilityLabel("File encoding \(current.displayName)")
        } else {
            label
                .fixedSize()
        }
        IDEStatusSeparator()
    }

    /// Error and warning totals; clicking opens the Problems tab. Hidden while there is nothing to
    /// report so a clean project keeps a quiet status bar.
    @ViewBuilder
    private var problemsStatus: some View {
        let errors = workspace.problems.errorCount
        let warnings = workspace.problems.warningCount
        if workspace.bottomTabs.isAvailable(.problems), errors > 0 || warnings > 0 {
            Button {
                workspace.showProblems()
            } label: {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    HStack(spacing: IDEAppearance.Spacing.tight) {
                        Image(systemName: "xmark.octagon.fill")
                            .foregroundStyle(errors > 0 ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                        Text("\(errors)")
                    }
                    HStack(spacing: IDEAppearance.Spacing.tight) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warnings > 0 ? IDEAppearance.ColorToken.warning : IDEAppearance.ColorToken.muted)
                        Text("\(warnings)")
                    }
                }
                .font(IDEAppearance.Typography.monoSmall.monospacedDigit())
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            .buttonStyle(.borderless)
            .modifier(IDEStatusItemHover())
            .help("Show Problems")
            .accessibilityLabel("\(errors) errors, \(warnings) warnings")
            .accessibilityHint("Show Problems")
            IDEStatusSeparator()
        }
    }

    /// What the language modules put in the bar (`IDELanguageModule.statusItems`), each followed by
    /// the bar's separator.
    @ViewBuilder
    private func moduleItems(_ placement: IDEStatusItem.Placement) -> some View {
        ForEach(workspace.statusItems(placement)) { item in
            // What an item does not style itself, it takes from the bar.
            item.content
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            IDEStatusSeparator()
        }
    }

    /// The active editor's actual line ending; the menu changes the ending used for new
    /// line breaks (existing text is not rewritten).
    @ViewBuilder
    private var lineEndingPicker: some View {
        let current = workspace.statusLineEnding
        Menu {
            ForEach(LineEnding.allCases, id: \.self) { ending in
                Toggle(ending.statusTitle, isOn: Binding(
                    get: { ending == current },
                    set: { _ in workspace.setStatusLineEnding(ending) }
                ))
            }
        } label: {
            Text(current.statusTitle)
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .modifier(IDEStatusItemHover())
        .help("Line ending for new line breaks")
        .accessibilityLabel("Line ending \(current.statusTitle)")
    }
}

private extension LineEnding {
    var statusTitle: String {
        switch self {
        case .lf: "LF"
        case .crlf: "CRLF"
        case .cr: "CR"
        }
    }
}

/// The dot between two items. One view, so every gap in the bar is the same.
private struct IDEStatusSeparator: View {
    var body: some View {
        Text("·")
            .font(IDEAppearance.Typography.monoSmall)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .accessibilityHidden(true)
    }
}

/// A tint behind a status item that can be clicked, like the breadcrumb's segments across the bar. It is
/// drawn past the item's edges and takes no room, so the items keep their spacing.
private struct IDEStatusItemHover: ViewModifier {
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: IDEAppearance.Radius.selection, style: .continuous)
                    .fill(isHovering ? IDEAppearance.ColorToken.hoverWash : Color.clear)
                    .padding(.horizontal, -IDEAppearance.Spacing.tight)
                    .padding(.vertical, -IDEAppearance.Spacing.xxs)
            }
            .onHover { isHovering = $0 }
    }
}

/// Vim mode's mode (`NORMAL`, `INSERT`…) and, after it, the `:` command line or the keys of an
/// unfinished command. Reads the shared status itself so a keystroke re-evaluates only this label.
private struct IDEVimStatusLabel: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let status = IDEVimStatus.shared
        if let label = status.modeLabel, let window = workspace.window,
           status.windowID == ObjectIdentifier(window) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Text(label)
                    .font(IDEAppearance.Typography.monoSmall.weight(.semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.accent)
                if !status.detail.isEmpty {
                    Text(status.detail)
                        .font(IDEAppearance.Typography.monoSmall)
                        .foregroundStyle(status.isCommandLine ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: 360, alignment: .leading)
                }
                IDEStatusSeparator()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Vim \(label.lowercased()) mode")
        }
    }
}

/// "N selected · Ln 12 · Col 4". The only part of the status bar that follows the caret, in a view
/// of its own so a caret move re-evaluates this and not the bar around it.
private struct IDEStatusPositionLabel: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEStatusPositionLabel")
        let position = workspace.position
        HStack(spacing: IDEAppearance.Spacing.sm) {
            if position.selectionLength > 0 {
                Text("\(position.selectionLength) selected")
                IDEStatusSeparator()
            }
            Text("Ln \(position.line)")
            IDEStatusSeparator()
            Text("Col \(position.column)")
        }
        // Digits of one width, so the items beside it hold still while the caret moves.
        .font(IDEAppearance.Typography.monoSmall.monospacedDigit())
        .foregroundStyle(IDEAppearance.ColorToken.muted)
    }
}

/// The breadcrumb reads the header context itself: handed down as a value, it made the whole status
/// bar depend on it, so every change of the open document's path or symbols (and its first
/// edit, which marks it modified) re-evaluated the bar around it (F21).
private struct IDEStatusBarBreadcrumb: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let headerContext = workspace.structure.headerContext
        let marksModified = workspace.preferences.markModifiedTabs
        let makeMenu = workspace.structure.breadcrumbMenu
        let onSelect = workspace.structure.selectBreadcrumb
        let items = headerContext.items
        if !items.isEmpty {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Image(systemName: "chevron.compact.right")
                            .font(.system(size: IDEAppearance.IconSize.breadcrumbChevron, weight: .medium))
                            .foregroundStyle(IDEAppearance.ColorToken.muted.opacity(IDEAppearance.Opacity.dimmed))
                            .accessibilityHidden(true)
                    }
                    IDEStatusBarBreadcrumbSegment(
                        item: item,
                        isLast: index == items.count - 1,
                        makeMenu: makeMenu,
                        onSelect: onSelect
                    )
                }
                if headerContext.isDirty && marksModified {
                    Circle()
                        .fill(IDEAppearance.ColorToken.accent)
                        .frame(width: IDEAppearance.Spacing.dirtyDotSize, height: IDEAppearance.Spacing.dirtyDotSize)
                        .accessibilityHidden(true)
                }
            }
            .lineLimit(1)
            .truncationMode(.head)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Breadcrumb")
        }
    }
}

/// Sizes its one child to its natural width, never more than `maximumWidth`, and lets it shrink
/// below that when the row is tight. Unlike `.frame(maxWidth:)` it does not expand to fill.
private struct IDECappedWidthLayout: Layout {
    let maximumWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else {
            return .zero
        }
        return child.sizeThatFits(ProposedViewSize(
            width: min(proposal.width ?? maximumWidth, maximumWidth),
            height: proposal.height
        ))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct IDEStatusBarBreadcrumbSegment: View {
    let item: IDEBreadcrumbItem
    let isLast: Bool
    let makeMenu: (IDEBreadcrumbItem) async -> NSMenu?
    let onSelect: (IDEBreadcrumbItem) -> Void

    @State private var isHovering = false
    @State private var isMenuOpen = false
    @State private var anchor = IDEMenuAnchor()

    var body: some View {
        // A `.frame(maxWidth:)` would grow every segment to the width the row offers.
        IDECappedWidthLayout(maximumWidth: 240) {
            Button(action: openMenu) {
                Text(item.title)
                    .font(isLast ? IDEAppearance.Typography.tabLabel.weight(.medium) : IDEAppearance.Typography.tabLabel)
                    .foregroundStyle(isLast || isHovering || isMenuOpen ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, IDEAppearance.Spacing.tight)
                    .background(
                        RoundedRectangle(cornerRadius: IDEAppearance.Radius.selection)
                            .fill(isMenuOpen || isHovering ? IDEAppearance.ColorToken.hoverWash : Color.clear)
                    )
            }
            .buttonStyle(.plain)
        }
        .background(IDEMenuAnchorView(anchor: anchor))
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(item.title)
        .accessibilityHint(help)
        .accessibilityAddTraits(.isButton)
    }

    private func openMenu() {
        Task { @MainActor in
            guard let menu = await makeMenu(item) else {
                onSelect(item)
                return
            }
            isMenuOpen = true
            // Returns once the menu closes.
            anchor.popUp(menu)
            isMenuOpen = false
        }
    }

    private var help: String {
        switch item.target {
        case .folder:
            "Show the contents of \(item.title)"
        case .package:
            "Show the packages and classes in \(item.title)"
        case .file:
            "Switch to another file in this folder"
        case .symbol:
            "Show the members around \(item.title)"
        }
    }
}

#Preview {
    IDEStatusBarPanel()
        .environment({
            let workspace = IDEWorkspace()
            workspace.statusLine = 12
            workspace.statusColumn = 4
            workspace.statusLanguage = "javascript"
            return workspace
        }())
        .preferredColorScheme(IDEAppearance.preferredColorScheme)
}
