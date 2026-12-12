import EditorIntelligence
import Foundation
import JavaIntelligence
import SwiftIntelligence

/// What inspection and intention commands ask of the window.
@MainActor
protocol IDEInspectionHost: AnyObject {
    /// Turns a rule off and drops its results from a batch run.
    func disableInspection(code: String, language: IDEInspectionLanguage)
    /// Turns an intention off.
    func disableIntention(_ id: String)
    /// Opens Settings on `domain`.
    func openSettings(_ domain: IDEPreferencesDomain)
    /// The ⌥↩ Run / Debug actions.
    func performRunCodeAction(_ command: CodeActionCommand)
    /// The ⌥↩ Inject language… action.
    func performInjectLanguageCommand(_ command: CodeActionCommand)
}

/// What the editor's ⌥↩ menu hands back, and the way into the inspection and intention settings.
@MainActor @Observable
final class IDEInspectionController {
    weak var host: (any IDEInspectionHost)?

    /// The intention Settings › Java › Intentions should select, until the pane has done it.
    var focusedIntentionID: String?

    @ObservationIgnored private let inspections: IDEWorkspaceInspections

    init(inspections: IDEWorkspaceInspections) {
        self.inspections = inspections
    }

    func attach(host: any IDEInspectionHost) {
        self.host = host
    }

    // MARK: - ⌥↩ commands

    /// An inspection command (change the active profile or open its settings), an intention or
    /// Inject language command, otherwise a Run / Debug action.
    func performCodeActionCommand(_ command: CodeActionCommand) {
        if command.id == IDEManualInjectionCodeActionProvider.injectCommand {
            host?.performInjectLanguageCommand(command)
            return
        }
        if command.id == JavaIntentionCommand.disable || command.id == JavaIntentionCommand.configure {
            performIntentionCommand(command)
            return
        }
        if [SwiftInspectionCommand.disable, SwiftInspectionCommand.configure, SwiftInspectionCommand.quiet].contains(command.id) {
            guard let code = command.arguments.first else { return }
            switch command.id {
            case SwiftInspectionCommand.disable:
                host?.disableInspection(code: code, language: .swift)
            case SwiftInspectionCommand.quiet:
                if let rule = SwiftInspectionRule(code: code) { inspections.edit { $0.swift.setSeverity(.noHighlighting, for: rule) } }
            default:
                showInspectionSettings(code: code, language: .swift)
            }
            return
        }
        guard let code = command.arguments.first, let rule = JavaInspectionRule(code: code) else {
            host?.performRunCodeAction(command)
            return
        }
        switch command.id {
        case JavaInspectionCommand.disable:
            inspections.edit { $0.setEnabled(false, for: rule) }
        case JavaInspectionCommand.quiet:
            inspections.edit { $0.setSeverity(.noHighlighting, for: rule) }
        case JavaInspectionCommand.configure:
            showInspectionSettings(for: rule)
        default:
            host?.performRunCodeAction(command)
        }
    }

    /// Turns an intention off, or opens Settings › Java › Intentions on it.
    private func performIntentionCommand(_ command: CodeActionCommand) {
        guard let id = command.arguments.first, JavaIntention.named(id) != nil else { return }
        switch command.id {
        case JavaIntentionCommand.disable:
            host?.disableIntention(id)
        case JavaIntentionCommand.configure:
            showIntentionSettings(id)
        default:
            break
        }
    }

    // MARK: - Settings

    /// Opens Settings › Java › Intentions with `id` selected.
    func showIntentionSettings(_ id: String) {
        focusedIntentionID = id
        host?.openSettings(.java)
    }

    /// Opens Settings › Java › Inspections with `rule` found, its group selected and its scopes open.
    func showInspectionSettings(for rule: JavaInspectionRule) {
        inspections.focusedRuleCode = rule.code
        host?.openSettings(.java)
    }

    func showInspectionSettings(code: String, language: IDEInspectionLanguage) {
        switch language {
        case .java:
            if let rule = JavaInspectionRule(code: code) { showInspectionSettings(for: rule) }
        case .swift:
            inspections.focusedRuleCode = code
            host?.openSettings(.swift)
        }
    }

    // MARK: - Titles

    /// The readable name of a diagnostic's code for the editor's hover ("java-inspection" +
    /// "string-comparison-identity" → the rule's title).
    nonisolated static func diagnosticTitle(source: String, code: String) -> String? {
        switch source {
        case "java-inspection": return JavaInspectionRule(code: code)?.title
        case SwiftInspection.diagnosticSource: return SwiftInspectionRule(code: code)?.title
        default: return nil
        }
    }
}
