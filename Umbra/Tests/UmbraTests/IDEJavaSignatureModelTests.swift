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

    // MARK: Header

    private func headerModel(
        visibility: JavaSignatureVisibility = .packagePrivate, interface: Bool = false, family: Bool = false, constructor: Bool = false
    ) -> IDEJavaSignatureModel {
        IDEJavaSignatureModel(
            methodName: "stage", parameters: [JavaSignatureParameter(oldIndex: 0, type: "int", name: "n")],
            returnType: constructor ? nil : "void", visibility: visibility, thrownTypes: ["IOException"],
            isConstructor: constructor, hasInterfaceMember: interface, isInFamily: family)
    }

    func testAHeaderModelStartsUnchangedAndPreviewsTheWholeDeclaration() {
        let model = headerModel(visibility: .public)
        XCTAssertFalse(model.canCommit)
        XCTAssertEqual(model.preview, "public void stage(int n) throws IOException")
        XCTAssertEqual(model.thrownText, "IOException")
    }

    func testChangingOnlyTheHeaderIsAChangeAndOnlyChangedKeysAreSent() {
        let model = headerModel()
        model.returnType = "long"
        XCTAssertTrue(model.canCommit)
        XCTAssertEqual(model.result["returnType"], "long")
        XCTAssertNil(model.result["visibility"])
        XCTAssertNil(model.result["thrownTypes"])
        XCTAssertNil(model.result["delegate"])

        model.visibility = .protected
        model.thrownText = "IOException, java.sql.SQLException"
        XCTAssertEqual(model.result["visibility"], "protected")
        XCTAssertEqual(JavaSignatureChange.strings(fromJSON: model.result["thrownTypes"]), ["IOException", "java.sql.SQLException"])

        model.thrownText = ""
        XCTAssertEqual(JavaSignatureChange.strings(fromJSON: model.result["thrownTypes"]), [], "clearing throws is a change")
    }

    func testTheFormOffersOnlyWhatTheFamilyAllows() {
        XCTAssertEqual(headerModel(interface: true).availableVisibilities, [.public])
        XCTAssertFalse(headerModel(family: true).availableVisibilities.contains(.private))
        XCTAssertTrue(headerModel().availableVisibilities.contains(.private))
    }

    func testHeaderProblemsBlockCommit() {
        let model = headerModel()
        model.returnType = "  "
        XCTAssertEqual(model.problem, "Enter a return type.")
        model.returnType = "void"
        model.thrownText = "not a type"
        XCTAssertNotNil(model.problem)
        XCTAssertFalse(model.canCommit)
        model.thrownText = "IOException"
        XCTAssertNil(model.problem)
    }

    func testADelegateNeedsTheNameOrTheParametersToChange() {
        let model = headerModel()
        model.keepsDelegate = true
        model.returnType = "int"
        XCTAssertEqual(model.problem, "A delegate needs a different name or parameter list.")
        model.addParameter()
        XCTAssertNil(model.problem)
        XCTAssertEqual(model.result["delegate"], "true")
        XCTAssertTrue(model.preview.contains("kept as a delegate"))
    }

    func testAConstructorHasNoReturnTypeToEdit() {
        let model = headerModel(constructor: true)
        XCTAssertNil(model.problem)
        model.visibility = .public
        XCTAssertTrue(model.canCommit)
        XCTAssertNil(model.result["returnType"])
        XCTAssertEqual(model.preview, "public stage(int n) throws IOException")
    }

    func testTheDescriptorCarriesTheHeader() throws {
        let descriptor = RefactoringDescriptor(
            id: .changeSignature, title: "Change Method Signature…", requiresSelection: false, parameterKeys: [],
            suggestedParameters: [
                "newName": "run", "parameters": JavaSignatureChange.json([JavaSignatureParameter(oldIndex: 0, type: "int", name: "a")]),
                "returnType": "String", "visibility": "protected", "thrownTypes": JavaSignatureChange.jsonStrings(["Exception"]),
                "isConstructor": "false", "interfaceMember": "true", "familySize": "2",
            ])
        let model = try XCTUnwrap(IDEJavaSignatureModel(descriptor: descriptor))
        XCTAssertEqual(model.preview, "protected String run(int a) throws Exception")
        XCTAssertEqual(model.availableVisibilities, [.public])
        XCTAssertTrue(model.isInFamily)
    }
}
