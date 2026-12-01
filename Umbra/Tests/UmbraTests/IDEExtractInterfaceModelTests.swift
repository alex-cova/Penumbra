import EditorIntelligence
import JavaIntelligence
import XCTest
@testable import Umbra

/// The state behind the Extract Interface form.
@MainActor
final class IDEExtractInterfaceModelTests: XCTestCase {
    private func members() -> [JavaExtractInterfaceMember] {
        [
            JavaExtractInterfaceMember(id: "add(int,int)", signature: "int add(int a, int b)", isSelected: true),
            JavaExtractInterfaceMember(id: "sub(int,int)", signature: "int sub(int a, int b)", isSelected: true),
            JavaExtractInterfaceMember(id: "toString()", signature: "String toString()", isSelected: false)
        ]
    }

    func testItStartsWithTheProvidersSuggestionAndIsReady() {
        let model = IDEExtractInterfaceModel(interfaceName: "ICalc", package: "p", members: members())
        XCTAssertEqual(model.selectedCount, 2)
        XCTAssertNil(model.problem)
        XCTAssertTrue(model.canCommit)
        XCTAssertTrue(model.useInterface)
        XCTAssertTrue(model.copyJavadoc)
    }

    func testAProblemBlocksCommitUntilFixed() {
        let model = IDEExtractInterfaceModel(interfaceName: "ICalc", package: "p", members: members())
        model.interfaceName = "1Bad"
        XCTAssertNotNil(model.problem)
        model.interfaceName = "ICalc"
        model.package = "not valid!"
        XCTAssertNotNil(model.problem)
        model.package = ""
        XCTAssertNil(model.problem, "the default package is fine")
        model.selectAll(false)
        XCTAssertEqual(model.problem, "Choose at least one method.")
        XCTAssertFalse(model.canCommit)
        model.toggle(2)
        XCTAssertTrue(model.canCommit)
    }

    func testTheResultIsWhatTheProviderReads() throws {
        let model = IDEExtractInterfaceModel(interfaceName: "ICalc", package: " p.api ", members: members())
        model.copyJavadoc = false
        model.useInterface = false
        model.toggle(1)
        let result = model.result
        XCTAssertEqual(result["interfaceName"], "ICalc")
        XCTAssertEqual(result["targetPackage"], "p.api")
        XCTAssertEqual(result["useInterface"], "false")
        XCTAssertEqual(result["copyJavadoc"], "false")
        let sent = try XCTUnwrap(JavaExtractInterfaceMember.members(fromJSON: result["members"]))
        XCTAssertEqual(sent.filter(\.isSelected).map(\.id), ["add(int,int)"])
    }

    func testItIsBuiltFromTheDescriptorsSuggestion() throws {
        let descriptor = RefactoringDescriptor(
            id: .extractInterface, title: "Extract Interface…", requiresSelection: false,
            parameterKeys: ["interfaceName", "targetPackage", "members", "useInterface", "copyJavadoc"],
            suggestedParameters: [
                "interfaceName": "ICalc", "targetPackage": "p", "members": JavaExtractInterfaceMember.json(members()),
                "useInterface": "true", "copyJavadoc": "false"
            ]
        )
        let model = try XCTUnwrap(IDEExtractInterfaceModel(descriptor: descriptor))
        XCTAssertEqual(model.interfaceName, "ICalc")
        XCTAssertFalse(model.copyJavadoc)
        XCTAssertNil(IDEExtractInterfaceModel(descriptor: RefactoringDescriptor(
            id: .extractInterface, title: "x", requiresSelection: false, parameterKeys: [], suggestedParameters: [:]
        )))
    }
}
