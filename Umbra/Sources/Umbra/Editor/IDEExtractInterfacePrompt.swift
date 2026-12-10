import AppKit
import EditorIntelligence
import JavaIntelligence
import Observation
import Penumbra
import SwiftUI

/// What Extract Interface asks: the interface's name and package, which of the class's public methods go into it,
/// and whether to use it in place of the class where that compiles. Pure state, so the form and its tests share the
/// rules.
@MainActor
@Observable
final class IDEExtractInterfaceModel {
    var interfaceName: String
    var package: String
    var members: [JavaExtractInterfaceMember]
    var useInterface: Bool
    var copyJavadoc: Bool

    init(interfaceName: String, package: String, members: [JavaExtractInterfaceMember], useInterface: Bool = true, copyJavadoc: Bool = true) {
        self.interfaceName = interfaceName
        self.package = package
        self.members = members
        self.useInterface = useInterface
        self.copyJavadoc = copyJavadoc
    }

    convenience init?(descriptor: RefactoringDescriptor) {
        guard let members = JavaExtractInterfaceMember.members(fromJSON: descriptor.suggestedParameters["members"]), !members.isEmpty else {
            return nil
        }
        self.init(
            interfaceName: descriptor.suggestedParameters["interfaceName"] ?? "", package: descriptor.suggestedParameters["targetPackage"] ?? "",
            members: members, useInterface: descriptor.suggestedParameters["useInterface"] != "false",
            copyJavadoc: descriptor.suggestedParameters["copyJavadoc"] != "false"
        )
    }

    var selectedCount: Int { members.filter(\.isSelected).count }

    /// Why the extraction cannot be planned, nil when it can.
    var problem: String? {
        if let problem = RenameTarget.validateIdentifier(interfaceName) {
            return problem
        }
        if let problem = RenameTarget.validatePackageName(package.trimmingCharacters(in: .whitespaces)) {
            return problem
        }
        if selectedCount == 0 {
            return "Choose at least one method."
        }
        return nil
    }

    var canCommit: Bool { problem == nil }

    func selectAll(_ selected: Bool) {
        for index in members.indices { members[index].isSelected = selected }
    }

    func toggle(_ index: Int) {
        guard members.indices.contains(index) else {
            return
        }
        members[index].isSelected.toggle()
    }

    /// What the form hands back to the provider.
    var result: [String: String] {
        [
            "interfaceName": interfaceName,
            "targetPackage": package.trimmingCharacters(in: .whitespaces),
            "members": JavaExtractInterfaceMember.json(members),
            "useInterface": useInterface ? "true" : "false",
            "copyJavadoc": copyJavadoc ? "true" : "false"
        ]
    }
}

/// Extract Interface: a popover under the caret.
@MainActor
final class IDEExtractInterfacePrompt: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    private var completion: (([String: String]?) -> Void)?

    func present(
        descriptor: RefactoringDescriptor,
        in textView: TextView,
        completion: @escaping ([String: String]?) -> Void
    ) {
        dismiss(result: nil)
        guard let model = IDEExtractInterfaceModel(descriptor: descriptor) else {
            completion(nil)
            return
        }
        self.completion = completion
        let anchorRange = textView.selectedRanges.first ?? NSRange(location: textView.selectedRange.location, length: 0)
        let view = IDEExtractInterfacePromptView(model: model, title: descriptor.title) { [weak self] result in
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

struct IDEExtractInterfacePromptView: View {
    @State var model: IDEExtractInterfaceModel
    let title: String
    let onFinish: ([String: String]?) -> Void
    @FocusState private var nameFocused: Bool

    init(model: IDEExtractInterfaceModel, title: String, onFinish: @escaping ([String: String]?) -> Void) {
        _model = State(initialValue: model)
        self.title = title
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text(title)
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            field("Name", text: $model.interfaceName, prompt: "Interface name", focused: true)
            field("Package", text: $model.package, prompt: "com.example")
            HStack {
                Text("Members to form the interface")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer()
                Button("All") { model.selectAll(true) }.buttonStyle(.link).font(IDEAppearance.Typography.caption)
                Button("None") { model.selectAll(false) }.buttonStyle(.link).font(IDEAppearance.Typography.caption)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                    ForEach(Array(model.members.enumerated()), id: \.offset) { index, member in
                        Toggle(isOn: Binding(get: { model.members[index].isSelected }, set: { _ in model.toggle(index) })) {
                            Text(member.signature)
                                .font(IDEAppearance.Typography.monoSmall)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(member.signature)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(220, CGFloat(model.members.count) * 22 + 8))
            Toggle("Copy Javadoc", isOn: $model.copyJavadoc)
                .toggleStyle(.checkbox)
                .font(IDEAppearance.Typography.caption)
            Toggle("Use \(model.interfaceName.isEmpty ? "the interface" : model.interfaceName) where possible", isOn: $model.useInterface)
                .toggleStyle(.checkbox)
                .font(IDEAppearance.Typography.caption)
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
        .frame(width: 420)
        .onAppear { nameFocused = true }
        .onExitCommand { onFinish(nil) }
    }

    private func field(_ label: String, text: Binding<String>, prompt: String, focused: Bool = false) -> some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Text(label)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(width: 60, alignment: .leading)
            if focused {
                TextField(prompt, text: text)
                    .textFieldStyle(.roundedBorder)
                    .font(IDEAppearance.Typography.monoSmall)
                    .focused($nameFocused)
            } else {
                TextField(prompt, text: text)
                    .textFieldStyle(.roundedBorder)
                    .font(IDEAppearance.Typography.monoSmall)
            }
        }
    }

    private func commit() {
        guard model.canCommit else {
            return
        }
        onFinish(model.result)
    }
}
