import AgentKit
import XCTest
@testable import Umbra

final class IDEACPChosenSettingsTests: XCTestCase {
    private let agent = UUID()

    private func option(_ id: String, category: String?, current: String, values: [String]) -> ACPConfigOption {
        var object: [String: JSONValue] = [
            "id": .string(id), "name": .string(id), "type": .string("select"), "currentValue": .string(current),
            "options": .array(values.map { .object(["value": .string($0), "name": .string($0)]) }),
        ]
        if let category { object["category"] = .string(category) }
        return ACPConfigOption(jsonValue: .object(object))
    }

    private var model: ACPConfigOption { option("model", category: "model", current: "auto", values: ["auto", "opus", "sol"]) }
    private var effort: ACPConfigOption { option("effortLevel", category: "thought_level", current: "medium", values: ["low", "medium", "high"]) }

    func testNothingChosenNeedsNothing() {
        XCTAssertNil(IDEACPChosenSettings().nextStep(models: nil, options: [model, effort]))
    }

    func testAChosenOptionIsSentUntilTheSessionShowsIt() {
        var chosen = IDEACPChosenSettings()
        chosen.chooseOption(effort, value: "high", agentID: agent)
        XCTAssertEqual(chosen.nextStep(models: nil, options: [model, effort]), .setOption(id: "effortLevel", value: "high"))
        let applied = option("effortLevel", category: "thought_level", current: "high", values: ["low", "medium", "high"])
        XCTAssertNil(chosen.nextStep(models: nil, options: [model, applied]))
    }

    func testTheModelGoesBeforeTheOptionsItChanges() {
        var chosen = IDEACPChosenSettings()
        chosen.chooseOption(effort, value: "high", agentID: agent)
        chosen.chooseOption(model, value: "sol", agentID: agent)
        XCTAssertEqual(chosen.nextStep(models: nil, options: [model, effort]), .setOption(id: "model", value: "sol"))
        XCTAssertEqual(
            chosen.nextStep(models: nil, options: [model, effort], excluding: ["option:model"]),
            .setOption(id: "effortLevel", value: "high"), "a request that did not take effect is not asked again")
    }

    func testAModelThatCameInTheModelsFieldUsesSetModel() {
        var chosen = IDEACPChosenSettings()
        chosen.chooseModel("claude-sonnet", agentID: agent)
        let state = ACPSessionModelState(
            currentModelId: "auto",
            availableModels: [ACPSessionModel(modelId: "auto", name: "Auto"), ACPSessionModel(modelId: "claude-sonnet", name: "Sonnet")])
        XCTAssertEqual(chosen.nextStep(models: state, options: []), .setModel("claude-sonnet"))
        var applied = state
        applied.currentModelId = "claude-sonnet"
        XCTAssertNil(chosen.nextStep(models: applied, options: []))
    }

    func testAValueTheAgentNoLongerOffersIsSkipped() {
        var chosen = IDEACPChosenSettings()
        chosen.chooseOption(effort, value: "max", agentID: agent)
        XCTAssertNil(chosen.nextStep(models: nil, options: [model, effort]))
        var gone = IDEACPChosenSettings()
        gone.chooseModel("retired", agentID: agent)
        let state = ACPSessionModelState(currentModelId: "auto", availableModels: [ACPSessionModel(modelId: "auto", name: "Auto")])
        XCTAssertNil(gone.nextStep(models: state, options: []))
    }

    func testChoosingAnOptionAgainReplacesItAndTheAgentsModeIsNotKept() {
        var chosen = IDEACPChosenSettings()
        chosen.chooseOption(effort, value: "low", agentID: agent)
        chosen.chooseOption(effort, value: "high", agentID: agent)
        chosen.chooseOption(option("mode", category: "mode", current: "vibe", values: ["vibe", "plan"]), value: "plan", agentID: agent)
        XCTAssertEqual(chosen.options, [.init(id: "effortLevel", value: "high")])
    }

    func testAnotherAgentsChoicesAreForgotten() {
        var chosen = IDEACPChosenSettings()
        chosen.chooseOption(effort, value: "high", agentID: agent)
        chosen.dropUnless(agentID: UUID())
        XCTAssertTrue(chosen.isEmpty)
        chosen.chooseOption(effort, value: "high", agentID: agent)
        chosen.chooseOption(effort, value: "low", agentID: UUID())
        XCTAssertEqual(chosen.options, [.init(id: "effortLevel", value: "low")], "a choice for a new agent starts over")
    }
}
