import AgentKit
import Foundation
import XCTest

@testable import Umbra

@MainActor
final class IDEAgentBridgeTests: XCTestCase {
    /// A run that is winding down can call the bridge after its window is gone.
    func testABridgeWhoseWindowIsGoneAnswersWithNothingAndRefusesWrites() async {
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        let bridge = IDEAgentBridge(workspace: workspace)
        bridge.workspace = nil

        XCTAssertEqual(bridge.agentUnsavedBuffers(), [:])
        XCTAssertEqual(bridge.agentEditorContext(), "")
        XCTAssertEqual(bridge.agentProblems(), [])
        XCTAssertEqual(bridge.agentOpenFilePaths(), [])
        XCTAssertNil(bridge.agentProjectRoot)
        XCTAssertNil(bridge.agentSelection())
        XCTAssertFalse(bridge.agentIsGradleProject)
        XCTAssertFalse(bridge.agentIsMavenProject)
        bridge.agentCancelGradle()
        bridge.agentCancelMaven()
        await bridge.agentSaveBuffers(relativePaths: ["A.txt"])
        do {
            try await bridge.agentCreateFile(relativePath: "A.txt", contents: "x")
            XCTFail("a closed window must refuse a write")
        } catch {}
    }
}
