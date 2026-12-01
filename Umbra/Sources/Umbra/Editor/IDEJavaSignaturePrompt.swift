import AppKit
import EditorIntelligence
import JavaIntelligence
import Observation
import Penumbra
import SwiftUI

/// The parameter list Change Method Signature edits: the method's name and a row per parameter, in the order they
/// will have. Pure state, so the form and its tests share the rules.
@MainActor
@Observable
final class IDEJavaSignatureModel {
    let methodName: String
    var newName: String
    private let original: [JavaSignatureParameter]
    var parameters: [JavaSignatureParameter]

    init(methodName: String, parameters: [JavaSignatureParameter]) {
        self.methodName = methodName
        newName = methodName
        original = parameters
        self.parameters = parameters
    }

    /// Built from the descriptor's suggestion: the method's name and its current parameters.
    convenience init?(descriptor: RefactoringDescriptor) {
        guard let list = JavaSignatureChange.parameters(fromJSON: descriptor.suggestedParameters["parameters"]) else { return nil }
        self.init(methodName: descriptor.suggestedParameters["newName"] ?? "method", parameters: list)
    }

    var isChanged: Bool { newName != methodName || parameters != original }

    /// Why the change cannot be applied, nil when it can.
    var problem: String? {
        RenameTarget.validateIdentifier(newName) ?? JavaSignatureChange.problem(in: parameters, oldCount: original.count)
    }

    var canCommit: Bool { isChanged && problem == nil }

    /// What the declaration will read like.
    var preview: String {
        "\(newName)(\(parameters.map { "\($0.type) \($0.name)" }.joined(separator: ", ")))"
    }

    func canMove(_ index: Int, by offset: Int) -> Bool { parameters.indices.contains(index + offset) }

    func move(_ index: Int, by offset: Int) {
        guard canMove(index, by: offset) else { return }
        parameters.swapAt(index, index + offset)
    }

    func remove(_ index: Int) {
        guard parameters.indices.contains(index) else { return }
        parameters.remove(at: index)
    }

    /// A new parameter at the end: `int value`, passed `0` by every call, the commonest need, to be edited.
    func addParameter() {
        var name = "value"
        var number = 2
        while parameters.contains(where: { $0.name == name }) {
            name = "value\(number)"
            number += 1
        }
        parameters.append(JavaSignatureParameter(oldIndex: nil, type: "int", name: name, callSiteValue: "0"))
    }

    /// What the form hands back to the provider.
    var result: [String: String] {
        ["newName": newName, "parameters": JavaSignatureChange.json(parameters)]
    }
}

/// Change Method Signature for Java: a popover under the caret with the method's parameter list to edit.
@MainActor
final class IDEJavaSignaturePrompt: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    private var completion: (([String: String]?) -> Void)?

    func present(
        descriptor: RefactoringDescriptor,
        in textView: TextView,
        completion: @escaping ([String: String]?) -> Void
    ) {
        dismiss(result: nil)
        guard let model = IDEJavaSignatureModel(descriptor: descriptor) else {
            completion(nil)
            return
        }
        self.completion = completion
        let anchorRange = textView.selectedRanges.first ?? NSRange(location: textView.selectedRange.location, length: 0)
        let view = IDEJavaSignaturePromptView(model: model) { [weak self] result in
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

struct IDEJavaSignaturePromptView: View {
    @State var model: IDEJavaSignatureModel
    let onFinish: ([String: String]?) -> Void

    init(model: IDEJavaSignatureModel, onFinish: @escaping ([String: String]?) -> Void) {
        _model = State(initialValue: model)
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text("Change Signature of \u{201C}\(model.methodName)\u{201D}")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Text("Name")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(width: 44, alignment: .leading)
                TextField("name", text: $model.newName)
                    .textFieldStyle(.roundedBorder)
                    .font(IDEAppearance.Typography.monoSmall)
                    .frame(width: 200)
            }
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Color.clear.frame(width: 44)
                header("Type", width: 150)
                header("Name", width: 110)
                header("Calls pass", width: 90)
            }
            ForEach(Array(model.parameters.enumerated()), id: \.offset) { index, parameter in
                row(index, parameter)
            }
            Button { model.addParameter() } label: { Label("Add Parameter", systemImage: "plus") }
                .buttonStyle(.link)
            Divider()
            Text(model.preview)
                .font(IDEAppearance.Typography.monoSmall)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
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
        .frame(width: 460)
        .onExitCommand { onFinish(nil) }
    }

    private func header(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .frame(width: width, alignment: .leading)
    }

    private func row(_ index: Int, _ parameter: JavaSignatureParameter) -> some View {
        let isNew = parameter.oldIndex == nil
        return HStack(spacing: IDEAppearance.Spacing.xs) {
            IDEIconButton(systemImage: "arrow.up", help: "Move up", isDisabled: !model.canMove(index, by: -1)) {
                model.move(index, by: -1)
            }
            IDEIconButton(systemImage: "arrow.down", help: "Move down", isDisabled: !model.canMove(index, by: 1)) {
                model.move(index, by: 1)
            }
            field("Type", text: Binding(get: { model.parameters[index].type }, set: { model.parameters[index].type = $0 }), width: 150)
            field("name", text: Binding(get: { model.parameters[index].name }, set: { model.parameters[index].name = $0 }), width: 110)
            if isNew {
                field("value", text: Binding(get: { model.parameters[index].callSiteValue }, set: { model.parameters[index].callSiteValue = $0 }), width: 90)
            } else {
                Color.clear.frame(width: 90)
            }
            IDEIconButton(systemImage: "minus.circle", help: "Remove this parameter") {
                model.remove(index)
            }
        }
        .ideIconButtonSize(.compact)
    }

    private func field(_ prompt: String, text: Binding<String>, width: CGFloat) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.roundedBorder)
            .font(IDEAppearance.Typography.monoSmall)
            .frame(width: width)
    }

    private func commit() {
        guard model.canCommit else { return }
        onFinish(model.result)
    }
}
