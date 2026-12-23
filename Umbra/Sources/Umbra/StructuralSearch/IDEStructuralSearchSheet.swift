import JavaIntelligence
import SwiftUI

/// Search Structurally / Replace Structurally: a pattern written as Java with `$name$` placeholders, what each
/// placeholder may match, and where to look. Matches go to the Usages tab; a replacement goes to the preview first.
struct IDEStructuralSearchSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    @FocusState private var patternFocused: Bool

    var body: some View {
        @Bindable var model = workspace.structuralSearch
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            HStack {
                Text(model.isReplacing ? "Replace Structurally" : "Search Structurally")
                    .font(IDEAppearance.Typography.sectionHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer()
                Picker("Language", selection: $model.language) {
                    ForEach(IDEStructuralSearchModel.Language.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Language")
                Menu("Templates") {
                    ForEach(model.templatesForLanguage) { template in
                        Button(template.title) { model.apply(template) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            label("Search template", detail: model.kind.map { "reads as \($0)" })
            editor($model.pattern, height: 96, accessibility: "Search template")
                .focused($patternFocused)
            Text(model.language == .swift
                ? "Swift with $name$ placeholders. A variable alone on a line with a count is any statements."
                : "Java with $name$ placeholders. A statement is $st$; and a parameter is $Type$ $name$.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            Toggle("Replace", isOn: $model.isReplacing)
                .toggleStyle(.checkbox)
                .font(IDEAppearance.Typography.caption)
            if model.isReplacing {
                label("Replacement template", detail: nil)
                editor($model.replacement, height: 64, accessibility: "Replacement template")
            }

            if !model.rows.isEmpty {
                variables($model.rows)
            }

            Picker("Scope", selection: $model.scope) {
                ForEach(IDEStructuralSearchModel.Scope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Scope")

            Text(model.problem ?? model.status)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(model.problem == nil ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.error)
                .lineLimit(3)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)

            HStack {
                if model.isRunning { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { workspace.dismissStructuralSearch() }
                    .keyboardShortcut(.cancelAction)
                if model.isReplacing {
                    Button("Replace…") { workspace.replaceStructurally() }
                        .disabled(!model.canReplace)
                }
                Button("Find") { workspace.runStructuralSearch() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canSearch)
            }
        }
        .padding(IDEAppearance.Spacing.md)
        .frame(width: 580)
        .onAppear { patternFocused = true }
    }

    private func label(_ title: String, detail: String?) -> some View {
        HStack {
            Text(title)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            if let detail {
                Text(detail)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted.opacity(0.7))
            }
        }
    }

    private func editor(_ text: Binding<String>, height: CGFloat, accessibility: String) -> some View {
        TextEditor(text: text)
            .font(IDEAppearance.Typography.monoSmall)
            .scrollContentBackground(.hidden)
            .padding(IDEAppearance.Spacing.xs)
            .frame(height: height)
            .background(IDEAppearance.ColorToken.workbench, in: RoundedRectangle(cornerRadius: IDEAppearance.Radius.control))
            .autocorrectionDisabled()
            .accessibilityLabel(accessibility)
    }

    private func variables(_ rows: Binding<[IDEStructuralSearchModel.Row]>) -> some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                header("Variable", width: 110)
                header("Min", width: 44)
                header("Max", width: 44)
                header("Text matches (regex)", width: 220)
                header("Not", width: 34)
            }
            ForEach(rows) { $row in
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Text("$\(row.name)$")
                        .font(IDEAppearance.Typography.monoSmall)
                        .frame(width: 110, alignment: .leading)
                        .lineLimit(1)
                    field("1", text: $row.minText, width: 44, label: "Minimum count of \(row.name)")
                    field("∞", text: $row.maxText, width: 44, label: "Maximum count of \(row.name)")
                    field("any", text: $row.textPattern, width: 220, label: "Text pattern of \(row.name)")
                    Toggle("Not", isOn: $row.negates)
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                        .frame(width: 34)
                        .disabled(row.textPattern.isEmpty)
                }
            }
        }
    }

    private func header(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
            .frame(width: width, alignment: .leading)
    }

    private func field(_ prompt: String, text: Binding<String>, width: CGFloat, label: String) -> some View {
        IDESearchField(text: text, placeholder: prompt, symbol: nil, font: IDEAppearance.Typography.monoSmall, accessibilityLabel: label)
            .frame(width: width)
    }
}
