import Foundation
import JavaIntelligence
import XCTest
@testable import Umbra

final class IDEJavaCompilerNoticeTests: XCTestCase {
    private func model(
        unresolved: [String] = [],
        processorOutput: [URL] = []
    ) -> JavaGradleProjectModel {
        let processorSet = JavaGradleProjectModel.SourceSet(name: "main", outputDirs: processorOutput)
        let processor = JavaGradleProjectModel.Subproject(path: ":processor", directory: URL(fileURLWithPath: "/p/processor"), sourceSets: [processorSet])
        let appSet = JavaGradleProjectModel.SourceSet(
            name: "main", sourceDirs: [URL(fileURLWithPath: "/p/app/src/main/java")],
            annotationProcessorProjects: [.init(projectPath: ":processor", sourceSetName: "main")]
        )
        let app = JavaGradleProjectModel.Subproject(path: ":app", directory: URL(fileURLWithPath: "/p/app"), sourceSets: [appSet])
        return JavaGradleProjectModel(formatVersion: 11, gradleVersion: "8.10", subprojects: [app, processor], unresolved: unresolved)
    }

    func testAnUnsyncedProjectShowsOneUnresolvedDependenciesBanner() {
        let notice = IDEJavaCompilerNotice.make(
            model: nil, compilerState: .waitingForModel, isJavaBuildActive: true, fileExists: { _ in false }
        )
        XCTAssertEqual(notice?.kind, .unresolvedDependencies)
        XCTAssertEqual(notice?.actionTitle, "Sync Project")
        XCTAssertTrue(notice?.message.contains("Unresolved dependencies") == true)
    }

    func testUnresolvedGradleDependenciesWinOverUnbuiltGeneratedCode() {
        let missing = URL(fileURLWithPath: "/p/processor/build/classes/java/main")
        let notice = IDEJavaCompilerNotice.make(
            model: model(unresolved: ["org.example:missing:1.0"], processorOutput: [missing]),
            compilerState: .ready, isJavaBuildActive: true, fileExists: { _ in false }
        )
        XCTAssertEqual(notice?.kind, .unresolvedDependencies)
        XCTAssertTrue(notice?.message.contains("org.example:missing:1.0") == true)
    }

    func testAnUnbuiltProcessorProjectShowsTheGeneratedCodeBanner() {
        let output = URL(fileURLWithPath: "/p/processor/build/classes/java/main")
        let notice = IDEJavaCompilerNotice.make(
            model: model(processorOutput: [output]), compilerState: .ready, isJavaBuildActive: true, fileExists: { _ in false }
        )
        XCTAssertEqual(notice?.kind, .unbuiltGeneratedCode)
        XCTAssertEqual(notice?.actionTitle, "Build")

        // Once the processor project's classes exist, the banner goes away: one notice, not a
        // per-file list of every unresolved generated symbol.
        XCTAssertNil(IDEJavaCompilerNotice.make(
            model: model(processorOutput: [output]), compilerState: .ready, isJavaBuildActive: true,
            fileExists: { $0 == output }
        ))
    }

    func testPlainFoldersHaveNoBanner() {
        XCTAssertNil(IDEJavaCompilerNotice.make(
            model: nil, compilerState: .ready, isJavaBuildActive: false, fileExists: { _ in false }
        ))
    }
}
