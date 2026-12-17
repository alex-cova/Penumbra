import AgentKit
import EditorIntelligence
import Foundation

/// Why an editor AI request (edit prediction, inline assist) could not be sent.
enum IDEEditorAIError: LocalizedError, Equatable {
    /// The chosen model is not ready: no key, not downloaded, Apple Intelligence off. The text is
    /// the same hint the AI chat shows.
    case notReady(String)
    /// The model runs on another machine and the user has not yet allowed code to be sent there.
    case needsConsent(provider: String)
    /// The provider restarted its answer after text had arrived; the partial answer was dropped.
    case restarted

    var errorDescription: String? {
        switch self {
        case let .notReady(hint):
            return hint
        case let .needsConsent(provider):
            return "\(provider) runs on another machine. Open the AI chat once to allow sending code there, "
                + "or set Editor AI Model to a model on this Mac in Settings ▸ Editor ▸ Code Completion."
        case .restarted:
            return "The model restarted its answer. Try again."
        }
    }
}

/// Edit prediction and inline assist on whichever model the user picked for editor AI edits
/// (Settings ▸ Editor), else the AI chat's default model.
///
/// The model, its key and the consent to send code to it are read again for every request, on the
/// main actor, so a change in Settings or in the AI chat applies to the next keystroke without
/// rebuilding the editor. A remote model is only used once the user has allowed sending code to
/// that host (the same consent the AI chat asks for); local models (Ollama, MLX, Apple) need none.
struct IDEEditorAIModel: AITextStreamingModel {
    enum Purpose: Sendable {
        /// Short, latency-bound answers: no reasoning.
        case editPrediction
        /// User-initiated rewrites: the model's own reasoning setting.
        case inlineAssist
    }

    let purpose: Purpose

    func stream(system: String, prompt: String, maxOutputTokens: Int) -> AsyncThrowingStream<String, Error> {
        let purpose = purpose
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (factory, choice) = try await MainActor.run { try Self.resolve() }
                    let client = try factory.client(for: choice, requiresTools: false)
                    let request = LLMRequest(
                        model: choice.model, system: system, items: [.user(prompt)],
                        reasoningEffort: purpose == .inlineAssist ? choice.effectiveReasoningEffort : nil,
                        maxOutputTokens: maxOutputTokens
                    )
                    var yieldedText = false
                    for try await event in client.stream(request) {
                        try Task.checkCancellation()
                        switch event {
                        case let .textDelta(delta):
                            yieldedText = true
                            continuation.yield(delta)
                        case .retrying:
                            // The provider resends the turn; text already passed on can't be taken back.
                            if yieldedText {
                                throw IDEEditorAIError.restarted
                            }
                        default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The client factory and model to use now, or why none can be used.
    @MainActor
    static func resolve(
        preferences: IDEPreferences = .shared, settings: IDEAgentSettings = .shared, aiSettings: IDEAISettings = .shared
    ) throws -> (IDEAgentClientFactory, IDEAIModelChoice) {
        let choice = modelChoice(preferences: preferences, settings: settings, aiSettings: aiSettings)
        if let hint = settings.setupHint(for: choice) {
            throw IDEEditorAIError.notReady(hint)
        }
        guard settings.hasAcceptedDisclosure(for: choice.provider) else {
            throw IDEEditorAIError.needsConsent(provider: choice.provider.title)
        }
        return (settings.clientFactory(), choice)
    }

    /// The model picked for editor AI edits, else the AI chat's default. An external (ACP) agent
    /// can't answer a plain completion, so a chat set to one falls back to the agent model.
    @MainActor
    static func modelChoice(preferences: IDEPreferences, settings: IDEAgentSettings, aiSettings: IDEAISettings) -> IDEAIModelChoice {
        if let key = preferences.editorAIModel, let choice = IDEAIModelChoice(parsing: key) {
            return choice
        }
        var choice = IDEAIChatController.defaultChoice(aiSettings: aiSettings, settings: settings)
        if choice.acpAgentID != nil {
            choice = settings.currentChoice
            choice.acpAgentID = nil
        }
        return choice
    }
}
