import EditorIntelligence
import JavaIntelligence
import XCTest
@testable import Umbra

/// The state behind Change Method Signature for Java, and what it hands back to the provider.
@MainActor
final class IDEJavaSignatureModelTests: XCTestCase {
    private func model() -> IDEJavaSignatureModel {
        IDEJavaSignatureModel(methodName: "stage", parameters: [
            JavaSignatureParameter(oldIndex: 0, type: "String", name: "item"),
            JavaSignatureParameter(oldIndex: 1, type: "int", name: "count"),
        ])
    }

    func testItStartsFromTheMethodsOwnParametersAndIsUnchanged() {
        let model = model()
        XCTAssertFalse(model.isChanged)
        XCTAssertFalse(model.canCommit)
        XCTAssertEqual(model.preview, "stage(String item, int count)")
        XCTAssertNil(model.problem)
    }

    func testMovingRemovingAndAddingChangeThePreview() {
        let model = model()
        model.move(0, by: 1)
        XCTAssertEqual(model.preview, "stage(int count, String item)")
        XCTAssertTrue(model.canCommit)
        XCTAssertFalse(model.canMove(1, by: 1))
        XCTAssertFalse(model.canMove(0, by: -1))
        model.move(1, by: -1)
        XCTAssertFalse(model.isChanged, "back where it was")

        model.remove(1)
        XCTAssertEqual(model.preview, "stage(String item)")
        model.addParameter()
        XCTAssertEqual(model.preview, "stage(String item, int value)")
        model.addParameter()
        XCTAssertEqual(model.parameters.last?.name, "value2", "a new name never collides")
        XCTAssertEqual(model.parameters.last?.callSiteValue, "0")
    }

    func testAProblemBlocksCommitUntilItIsFixed() {
        let model = model()
        model.addParameter()
        model.parameters[2].callSiteValue = ""
        XCTAssertNotNil(model.problem, "a new parameter needs the value calls pass")
        XCTAssertFalse(model.canCommit)
        model.parameters[2].callSiteValue = "1"
        XCTAssertTrue(model.canCommit)
        model.newName = "1bad"
        XCTAssertNotNil(model.problem)
    }

    func testRenamingTheMethodAloneIsAChange() {
        let model = model()
        model.newName = "step"
        XCTAssertTrue(model.canCommit)
        XCTAssertEqual(model.result["newName"], "step")
    }

    func testTheResultRoundTripsThroughTheProvidersJSON() throws {
        let model = model()
        model.move(1, by: -1)
        model.addParameter()
        let decoded = try XCTUnwrap(JavaSignatureChange.parameters(fromJSON: model.result["parameters"]))
        XCTAssertEqual(decoded, model.parameters)
        XCTAssertEqual(decoded.map(\.oldIndex), [1, 0, nil])
    }

    func testItIsBuiltFromTheDescriptorsSuggestion() throws {
        let list = [JavaSignatureParameter(oldIndex: 0, type: "int", name: "a")]
        let descriptor = RefactoringDescriptor(
            id: .changeSignature, title: "Change Method Signature…", requiresSelection: false,
            parameterKeys: ["newName", "parameters"],
            suggestedParameters: ["newName": "run", "parameters": JavaSignatureChange.json(list)]
        )
        let model = try XCTUnwrap(IDEJavaSignatureModel(descriptor: descriptor))
        XCTAssertEqual(model.preview, "run(int a)")
    }
}
