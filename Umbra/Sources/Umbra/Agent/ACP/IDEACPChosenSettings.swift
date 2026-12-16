import AgentKit
import Foundation

/// What the user picked in an ACP chat's model picker (the model, effort, speed and the agent's other
/// options), kept by the chat so a new agent session starts with it. The picker only changes the live
/// session, and `/clear`, a settings change or a lost process starts a new one on the agent's defaults.
///
/// Pure: `nextStep` says what a freshly connected session still needs, and the conversation sends it.
struct IDEACPChosenSettings: Equatable {
    struct Option: Equatable {
        var id: String
        var value: String
    }

    enum Step: Equatable {
        case setModel(String)
        case setOption(id: String, value: String)

        /// Names the step so one that did not take effect is not tried twice in a row.
        var key: String {
            switch self {
            case .setModel:
                "model"
            case .setOption(let id, _):
                "option:\(id)"
            }
        }
    }

    /// The agent these choices were made for. Another agent's ids and values mean nothing to this one.
    private(set) var agentID: UUID?
    private(set) var modelID: String?
    /// In the order they were chosen; choosing an option again moves it to the end.
    private(set) var options: [Option] = []

    var isEmpty: Bool { modelID == nil && options.isEmpty }

    mutating func chooseModel(_ modelID: String, agentID: UUID?) {
        adopt(agentID)
        self.modelID = modelID
    }

    /// An option of the agent's `mode` category is not kept: Umbra sets it from the chat's permission mode.
    mutating func chooseOption(_ option: ACPConfigOption, value: String, agentID: UUID?) {
        guard option.category != "mode" else {
            return
        }
        // The model is one choice whether the agent offers it in `models` or as an option.
        if option.isModelOption {
            return chooseModel(value, agentID: agentID)
        }
        adopt(agentID)
        options.removeAll { $0.id == option.id }
        options.append(Option(id: option.id, value: value))
    }

    /// Forgets everything when the choices belong to an agent other than `agentID`.
    mutating func dropUnless(agentID: UUID?) {
        if self.agentID != agentID { self = Self() }
    }

    private mutating func adopt(_ agentID: UUID?) {
        if self.agentID != agentID { self = Self(agentID: agentID) }
    }

    private init(agentID: UUID?) { self.agentID = agentID }

    init() {}

    /// The next request that brings a session that advertises `models` and `options` to what was chosen, or
    /// nil when it already matches. The model goes first because it can change which other options exist (Kiro
    /// sends a model's effort levels once it is selected). A value the agent no longer offers is skipped.
    func nextStep(models: ACPSessionModelState?, options advertised: [ACPConfigOption], excluding tried: Set<String> = []) -> Step? {
        let modelOption = advertised.first { $0.isModelOption && !$0.selectableChoices.isEmpty }
        if let modelID {
            if let modelOption {
                if let step = step(for: Option(id: modelOption.id, value: modelID), in: advertised), !tried.contains(step.key) {
                    return step
                }
            } else if let models, models.currentModelId != modelID,
                      models.availableModels.contains(where: { $0.modelId == modelID }),
                      !tried.contains(Step.setModel(modelID).key) {
                return .setModel(modelID)
            }
        }
        for option in options where option.id != modelOption?.id {
            if let step = step(for: option, in: advertised), !tried.contains(step.key) {
                return step
            }
        }
        return nil
    }

    private func step(for option: Option, in advertised: [ACPConfigOption]) -> Step? {
        guard let current = advertised.first(where: { $0.id == option.id }),
              current.selectableChoices.contains(where: { $0.value == option.value }),
              current.currentValueDescription != option.value else { return nil }
        return .setOption(id: option.id, value: option.value)
    }
}
