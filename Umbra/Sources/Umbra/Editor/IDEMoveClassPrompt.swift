import AppKit
import EditorIntelligence
import JavaIntelligence
import Observation
import Penumbra
import SwiftUI

/// What Move Class asks when the project has more than one source root: the package and the root (the module and
/// source set) the type goes to. Pure state, so the form and its tests share the rules.
@MainActor
@Observable
final class IDEMoveClassModel {
    let roots: [JavaMoveTargetRoot]
    private let originalRoot: String
    var package: String
    var selectedRoot: String

    init(roots: [JavaMoveTargetRoot], package: String = "") {
        self.roots = roots
        originalRoot = roots.first(where: \.isCurrent)?.path ?? roots.first?.path ?? ""
        self.package = package
        selectedRoot = originalRoot
    }

    convenience init?(descriptor: RefactoringDescriptor) {
        guard let roots = JavaMoveTargetRoot.roots(fromJSON: descriptor.suggestedParameters["roots"]), !roots.isEmpty else { return nil }
        self.init(roots: roots, package: descriptor.suggestedParameters["targetPackage"] ?? "")
        if let chosen = descriptor.suggestedParameters["targetRoot"], roots.contains(where: { $0.path == chosen }) {
            selectedRoot = chosen
        }
    }

    var changesRoot: Bool { selectedRoot != originalRoot }

    var selectedLabel: String { roots.first(where: { $0.path == selectedRoot })?.label ?? "" }

    /// Why the move cannot be planned, nil when it can.
    var problem: String? { RenameTarget.validatePackageName(package.trimmingCharacters(in: .whitespaces)) }

    var canCommit: Bool { problem == nil }

    /// Where the file will be written, relative to the root: `p/app/Util.java` without the file name's part the
    /// planner decides, so the user sees the package turned into folders.
    var destinationFolder: String {
        let trimmed = package.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "(default package)" : trimmed.replacingOccurrences(of: ".", with: "/")
    }

    var result: [String: String] {
        ["targetPackage": package.trimmingCharacters(in: .whitespaces), "targetRoot": selectedRoot]
    }
}

/// Move Class when there is a root to choose: a popover under the caret.
@MainActor
final class IDEMoveClassPrompt: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    private var completion: (([String: String]?) -> Void)?

    func present(
        descriptor: RefactoringDescriptor,
        in textView: TextView,
        completion: @escaping ([String: String]?) -> Void
    ) {
        dismiss(result: nil)
        guard let model = IDEMoveClassModel(descriptor: descriptor) else {
            completion(nil)
            return
        }
        self.completion = completion
        let anchorRange = textView.selectedRanges.first ?? NSRange(location: textView.selectedRange.location, length: 0)
        let view = IDEMoveClassPromptView(model: model, title: descriptor.title) { [weak self] result in
            self?.dismiss(result: result)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: view.preferredColorScheme(IDEAppearance.preferredColorScheme))
        self.popover = popover
        let caret = textView.caretRectInViewport(at: anchorRange.location)
        let anchor = caret.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 16) : caret.insetBy(dx: 0, dy: -1)
        popover.show(relativeTo: anchor, of: textView, preferredEdge: .maxY)
    }

    private func dismiss(result: [String: String]?) {
        let pending = completion
        completion = nil
        let current = popover
        popover = nil
        current?.close()
        pending?(result)
    }

    func popoverDidClose(_ notification: Notification) {
        dismiss(result: nil)
    }
}

struct IDEMoveClassPromptView: View {
    @State var model: IDEMoveClassModel
    let title: String
    let onFinish: ([String: String]?) -> Void
    @FocusState private var packageFocused: Bool

    init(model: IDEMoveClassModel, title: String, onFinish: @escaping ([String: String]?) -> Void) {
        _model = State(initialValue: model)
        self.title = title
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text(title)
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            HStack(spacing: IDEAppearance.Spacing.xs) {
                label("Package")
                TextField("com.example", text: $model.package)
                    .textFieldStyle(.roundedBorder)
                    .font(IDEAppearance.Typography.monoSmall)
                    .focused($packageFocused)
            }
            HStack(spacing: IDEAppearance.Spacing.xs) {
                label("Module")
                Picker("Module", selection: $model.selectedRoot) {
                    ForEach(model.roots, id: \.path) { root in
                        Text(root.isCurrent ? "\(root.label) (current)" : root.label).tag(root.path)
                    }
                }
                .labelsHidden()
            }
            Text("\(model.selectedLabel) \u{203A} \(model.destinationFolder)")
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .lineLimit(1)
            Text(model.problem ?? " ")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.error)
                .lineLimit(2)
            HStack {
                Spacer()
                Button("Cancel") { onFinish(nil) }
                Button("Refactor") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canCommit)
            }
        }
        .padding(IDEAppearance.Spacing.md)
        .frame(width: 380)
        .onAppear { packageFocused = true }
        .onExitCommand { onFinish(nil) }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .frame(width: 60, alignment: .leading)
    }

    private func commit() {
        guard model.canCommit else { return }
        onFinish(model.result)
    }
}
