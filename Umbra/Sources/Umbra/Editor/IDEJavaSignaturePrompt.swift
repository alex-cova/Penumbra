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

    /// The method's header as it is now. `knowsHeader` is false for a model built without it (the form then shows
    /// the name and parameters only).
    let knowsHeader: Bool
    let isConstructor: Bool
    /// An interface method is always public, and every override follows it.
    let hasInterfaceMember: Bool
    /// More than one method in the override family: it cannot be made private.
    let isInFamily: Bool
    private let originalReturnType: String
    private let originalVisibility: JavaSignatureVisibility
    private let originalThrown: [String]
    var returnType: String
    var visibility: JavaSignatureVisibility
    /// The `throws` list as typed, comma separated.
    var thrownText: String
    var keepsDelegate = false

    init(
        methodName: String, parameters: [JavaSignatureParameter], returnType: String? = nil,
        visibility: JavaSignatureVisibility = .packagePrivate, thrownTypes: [String] = [],
        isConstructor: Bool = false, hasInterfaceMember: Bool = false, isInFamily: Bool = false
    ) {
        self.methodName = methodName
        newName = methodName
        original = parameters
        self.parameters = parameters
        knowsHeader = returnType != nil || isConstructor
        self.isConstructor = isConstructor
        self.hasInterfaceMember = hasInterfaceMember
        self.isInFamily = isInFamily
        originalReturnType = returnType ?? ""
        originalVisibility = visibility
        originalThrown = thrownTypes
        self.returnType = returnType ?? ""
        self.visibility = visibility
        thrownText = thrownTypes.joined(separator: ", ")
    }

    /// Built from the descriptor's suggestion: the method's name, its current parameters and its header.
    convenience init?(descriptor: RefactoringDescriptor) {
        let suggested = descriptor.suggestedParameters
        guard let list = JavaSignatureChange.parameters(fromJSON: suggested["parameters"]) else { return nil }
        self.init(
            methodName: suggested["newName"] ?? "method", parameters: list, returnType: suggested["returnType"],
            visibility: suggested["visibility"].flatMap(JavaSignatureVisibility.init(rawValue:)) ?? .packagePrivate,
            thrownTypes: JavaSignatureChange.strings(fromJSON: suggested["thrownTypes"]) ?? [],
            isConstructor: suggested["isConstructor"] == "true", hasInterfaceMember: suggested["interfaceMember"] == "true",
            isInFamily: (Int(suggested["familySize"] ?? "") ?? 1) > 1)
    }

    var thrownTypes: [String] {
        thrownText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private var returnTypeChanged: Bool {
        knowsHeader && !isConstructor && returnType.filter { !$0.isWhitespace } != originalReturnType.filter { !$0.isWhitespace }
    }
    private var visibilityChanged: Bool { knowsHeader && visibility != originalVisibility }
    private var thrownChanged: Bool { knowsHeader && thrownTypes != originalThrown }
    private var signatureChanged: Bool { newName != methodName || parameters != original }

    var isChanged: Bool { signatureChanged || returnTypeChanged || visibilityChanged || thrownChanged }

    /// The access levels the form offers: an interface method stays public, and a method with overrides is never private.
    var availableVisibilities: [JavaSignatureVisibility] {
        if hasInterfaceMember { return [.public] }
        return JavaSignatureVisibility.allCases.filter { !($0 == .private && isInFamily) }
    }

    /// Why the change cannot be applied, nil when it can.
    var problem: String? {
        if let problem = RenameTarget.validateIdentifier(newName) ?? JavaSignatureChange.problem(in: parameters, oldCount: original.count) {
            return problem
        }
        if knowsHeader {
            if !isConstructor, returnType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a return type." }
            if let bad = thrownTypes.first(where: { !isTypeName($0) }) { return "\u{201C}\(bad)\u{201D} is not a type name." }
            if keepsDelegate, !signatureChanged { return "A delegate needs a different name or parameter list." }
        }
        return nil
    }

    var canCommit: Bool { isChanged && problem == nil }

    /// What the declaration will read like.
    var preview: String {
        let list = "\(newName)(\(parameters.map { "\($0.type) \($0.name)" }.joined(separator: ", ")))"
        guard knowsHeader else { return list }
        var text = (visibility.keyword.map { $0 + " " } ?? "") + (isConstructor ? "" : returnType + " ") + list
        if !thrownTypes.isEmpty { text += " throws " + thrownTypes.joined(separator: ", ") }
        if keepsDelegate { text += "   (old \(methodName) kept as a delegate)" }
        return text
    }

    private func isTypeName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { part in
            guard let first = part.first, first.isLetter || first == "_" || first == "$" else { return false }
            return part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
        }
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
        var result = ["newName": newName, "parameters": JavaSignatureChange.json(parameters)]
        // Only what changed: a missing key leaves that part of the header as it is.
        if returnTypeChanged { result["returnType"] = returnType.trimmingCharacters(in: .whitespacesAndNewlines) }
        if visibilityChanged { result["visibility"] = visibility.rawValue }
        if thrownChanged { result["thrownTypes"] = JavaSignatureChange.jsonStrings(thrownTypes) }
        if keepsDelegate { result["delegate"] = "true" }
        return result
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
            if model.knowsHeader { headerRows }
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
            if model.knowsHeader && !model.isConstructor {
                Toggle("Keep the old method as a delegate", isOn: $model.keepsDelegate)
                    .toggleStyle(.checkbox)
                    .font(IDEAppearance.Typography.caption)
                    .help("Old callers keep calling it; it forwards to the new method.")
            }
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

    /// Return type, access level and `throws`: the method's header, applied to every method in its override family.
    private var headerRows: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Text("Access")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(width: 44, alignment: .leading)
                Picker("Access", selection: $model.visibility) {
                    ForEach(model.availableVisibilities, id: \.self) { Text(Self.title(of: $0)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 130)
                .disabled(model.availableVisibilities.count < 2)
                if !model.isConstructor {
                    Text("Returns")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                    field("type", text: $model.returnType, width: 130)
                }
            }
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Text("Throws")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(width: 44, alignment: .leading)
                field("IOException, SQLException", text: $model.thrownText, width: 280)
            }
        }
    }

    private static func title(of visibility: JavaSignatureVisibility) -> String {
        switch visibility {
        case .public: return "public"
        case .protected: return "protected"
        case .packagePrivate: return "package-private"
        case .private: return "private"
        }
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
