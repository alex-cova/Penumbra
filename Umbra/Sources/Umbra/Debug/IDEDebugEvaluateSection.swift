import SwiftUI

/// The Evaluate section of the debugger pane: draft field, submission,
/// watch buttons, and the list of evaluated values.
struct IDEDebugEvaluateSection: View {
    @Environment(IDEWorkspace.self) private var workspace
    let session: JavaDebugSession
    @FocusState.Binding var evaluateFieldFocused: Bool
    @FocusState.Binding var isEvaluateListFocused: Bool
    @Binding var handledFocusRequest: Int
    @Binding var pane: IDEDebugPanel.Pane

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Evaluate")
                    .font(IDEAppearance.Typography.caption.weight(.semibold))
                Spacer()
                if !session.evaluationDraft.isEmpty {
                    Button("Add to Watches") { workspace.debugger.addWatch(session.evaluationDraft) }
                        .buttonStyle(.plain)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                if !session.evaluations.isEmpty {
                    Button("Clear") { session.clearEvaluations() }
                        .buttonStyle(.plain)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.xs)
            IDETextField(
                text: Bindable(session).evaluationDraft,
                placeholder: "Expression, then Return",
                font: IDEAppearance.Typography.monoSmall,
                focused: $evaluateFieldFocused
            ) {
                submitEvaluation(session)
            }
            .disabled(!session.isStopped)
            .onKeyPress(.downArrow) {
                    isEvaluateListFocused = true
                    return .handled
                }
                .onKeyPress(.escape) {
                    if session.evaluationDraft.isEmpty {
                        return .ignored
                    }
                    session.evaluationDraft = ""
                    return .handled
                }
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.bottom, IDEAppearance.Spacing.xs)
            IDEDebugValueList(
                debugger: workspace.debugger, focusEditor: workspace.focusActiveEditor,
                session: session,
                groups: [.init(roots: evaluationRoots(session))],
                resetID: session.evaluations.map { "\($0.id)" }.joined(separator: ","),
                emptyMessage: session.isStopped ? "Evaluate an expression to see its value." : "Pause the program to evaluate.",
                onAddWatch: { workspace.debugger.addWatch($0) },
                listFocus: $isEvaluateListFocused
            )
        }
        .onAppear { focusEvaluationFieldIfRequested(session) }
        .onChange(of: session.evaluationFocusRequest) { _, _ in focusEvaluationFieldIfRequested(session) }
    }

    private func evaluationRoots(_ session: JavaDebugSession) -> [JavaDebugValue] {
        session.evaluations.map { evaluation in
            switch evaluation.outcome {
            case .value(let value):
                JavaDebugValue(
                    name: evaluation.expression, type: value.type, value: value.value,
                    expression: value.expression.isEmpty ? evaluation.expression : value.expression,
                    hasChildren: value.hasChildren, children: value.children
                )
            case .failure(let message):
                JavaDebugValue(name: evaluation.expression, type: "", value: message, expression: evaluation.expression)
            }
        }
    }

    private func submitEvaluation(_ session: JavaDebugSession) {
        let expression = session.evaluationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty else {
            return
        }
        Task { await session.evaluate(expression) }
    }

    /// The field may not exist yet when ⌥F8 opens this tab, so the request is compared on appearing too.
    private func focusEvaluationFieldIfRequested(_ session: JavaDebugSession) {
        guard handledFocusRequest != session.evaluationFocusRequest else {
            return
        }
        handledFocusRequest = session.evaluationFocusRequest
        pane = .debugger
        Task { @MainActor in evaluateFieldFocused = true }
    }
}
