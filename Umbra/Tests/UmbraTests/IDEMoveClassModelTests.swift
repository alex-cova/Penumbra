import EditorIntelligence
import JavaIntelligence
import XCTest
@testable import Umbra

/// The state behind Move Class when a source root can be chosen.
@MainActor
final class IDEMoveClassModelTests: XCTestCase {
    private let roots = [
        JavaMoveTargetRoot(label: ":app main", path: "/p/app/src/main/java", isCurrent: false),
        JavaMoveTargetRoot(label: ":core main", path: "/p/core/src/main/java", isCurrent: true),
    ]

    func testItStartsOnTheRootTheTypeIsIn() {
        let model = IDEMoveClassModel(roots: roots)
        XCTAssertEqual(model.selectedRoot, "/p/core/src/main/java")
        XCTAssertFalse(model.changesRoot)
        XCTAssertEqual(model.selectedLabel, ":core main")
    }

    func testChoosingAnotherRootIsReportedAndSentBack() {
        let model = IDEMoveClassModel(roots: roots)
        model.package = " p.app "
        model.selectedRoot = "/p/app/src/main/java"
        XCTAssertTrue(model.changesRoot)
        XCTAssertEqual(model.result, ["targetPackage": "p.app", "targetRoot": "/p/app/src/main/java"])
        XCTAssertEqual(model.destinationFolder, "p/app")
    }

    func testABadPackageBlocksCommit() {
        let model = IDEMoveClassModel(roots: roots)
        model.package = "1bad.pkg"
        XCTAssertNotNil(model.problem)
        XCTAssertFalse(model.canCommit)
        model.package = "good.pkg"
        XCTAssertTrue(model.canCommit)
    }

    func testItIsBuiltFromTheDescriptorsSuggestion() throws {
        let descriptor = RefactoringDescriptor(
            id: .moveClass, title: "Move Class…", requiresSelection: false,
            parameterKeys: ["targetPackage", "targetRoot", "roots"],
            suggestedParameters: [
                "targetPackage": "", "targetRoot": "/p/app/src/main/java", "roots": JavaMoveTargetRoot.json(roots)
            ]
        )
        let model = try XCTUnwrap(IDEMoveClassModel(descriptor: descriptor))
        XCTAssertEqual(model.selectedRoot, "/p/app/src/main/java", "the suggestion's root wins over the current one")
        XCTAssertNil(IDEMoveClassModel(descriptor: RefactoringDescriptor(
            id: .moveClass, title: "Move Class…", requiresSelection: false, parameterKeys: ["targetPackage"], suggestedParameters: [:]
        )))
    }
}
