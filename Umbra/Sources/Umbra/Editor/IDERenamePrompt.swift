import AppKit
import EditorIntelligence
import Penumbra
import SwiftUI

/// The inline "new name" prompt: a popover at the caret with a text field and live validation.
/// Return confirms (when the name is valid), Escape or a click elsewhere cancels.
@MainActor
final class IDERenamePrompt: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    /// Called once with the entered name (nil when cancelled) and whether to search comments and strings too.
    private var completion: ((String?, Bool) -> Void)?

    func present(target: RenameTarget, in textView: TextView, completion: @escaping (String?, Bool) -> Void) {
        dismiss(result: nil, includesText: false)
        self.completion = completion
        let view = IDERenamePromptView(target: target) { [weak self] name, includesText in
            self?.dismiss(result: name, includesText: includesText)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: view.preferredColorScheme(IDEAppearance.preferredColorScheme))
        self.popover = popover
        let caret = textView.caretRectInViewport(at: target.range.start.utf16Offset)
        let anchor = caret.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 16) : caret.insetBy(dx: 0, dy: -1)
        popover.show(relativeTo: anchor, of: textView, preferredEdge: .maxY)
    }

    private func dismiss(result: String?, includesText: Bool) {
        let pending = completion
        completion = nil
        let current = popover
        popover = nil
        current?.close()
        pending?(result, includesText)
    }

    func popoverDidClose(_ notification: Notification) {
        // Escape or a click outside: treat as cancel unless a result already went out.
        dismiss(result: nil, includesText: false)
    }
}

private struct IDERenamePromptView: View {
    let target: RenameTarget
    let onFinish: (String?, Bool) -> Void

    @State private var name: String
    @State private var includesText: Bool
    @FocusState private var isFocused: Bool

    init(target: RenameTarget, onFinish: @escaping (String?, Bool) -> Void) {
        self.target = target
        self.onFinish = onFinish
        _name = State(initialValue: target.currentName)
        _includesText = State(initialValue: target.offersTextOccurrences && IDEPreferences.shared.renameSearchesTextOccurrences)
    }

    private var problem: String? {
        name == target.currentName ? nil : target.validate(name)
    }

    private var title: String {
        target.kindDescription.map { "Rename \($0)" } ?? "Rename"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Text(title)
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            TextField("New name", text: $name)
                .textFieldStyle(.roundedBorder)
                .font(IDEAppearance.Typography.monoSmall)
                .focused($isFocused)
                .onSubmit(commit)
                .frame(width: 240)
                .accessibilityLabel("New name")
            if target.offersTextOccurrences {
                Toggle("Search in comments and strings", isOn: $includesText)
                    .toggleStyle(.checkbox)
                    .font(IDEAppearance.Typography.caption)
                    .accessibilityLabel("Search in comments and strings")
            }
            Text(problem ?? " ")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.error)
                .lineLimit(2)
                .frame(width: 240, alignment: .leading)
        }
        .padding(IDEAppearance.Spacing.md)
        .onAppear {
            isFocused = true
            guard IDEPreferences.shared.preselectsRenamedName else { return }
            // The field editor takes focus a moment after `isFocused` flips; select once it has.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            }
        }
        .onExitCommand { onFinish(nil, false) }
    }

    private func commit() {
        guard problem == nil else { return }
        let searches = target.offersTextOccurrences && includesText
        if target.offersTextOccurrences { IDEPreferences.shared.renameSearchesTextOccurrences = includesText }
        onFinish(name == target.currentName ? nil : name, searches)
    }
}
