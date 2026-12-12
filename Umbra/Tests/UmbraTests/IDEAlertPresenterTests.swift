@testable import Umbra
import XCTest

/// A workspace's questions go to its presenter, so a test can say yes as well as no.
@MainActor
final class IDEAlertPresenterTests: XCTestCase {
    private func makeWorkspace(_ presenter: ScriptedAlertPresenter) -> IDEWorkspace {
        IDEWorkspace.isSessionPersistenceEnabled = false
        let workspace = IDEWorkspace()
        workspace.alertPresenter = presenter
        return workspace
    }

    func testSkillToolsAreGrantedWhenTheUserAllowsThem() async {
        let presenter = ScriptedAlertPresenter([.confirm])
        let workspace = makeWorkspace(presenter)

        let allowed = await workspace.agentBridge.agentConfirmSkillTools(
            kind: "command", name: "fix", source: ".claude/commands", tools: ["Bash(swift test)"])

        XCTAssertTrue(allowed)
        XCTAssertEqual(presenter.asked.count, 1)
        XCTAssertTrue(presenter.asked.first?.detail?.contains("Bash(swift test)") == true)
        workspace.teardown()
    }

    func testSkillToolsAreRefusedWhenTheUserDeclines() async {
        let presenter = ScriptedAlertPresenter([.decline])
        let workspace = makeWorkspace(presenter)

        let allowed = await workspace.agentBridge.agentConfirmSkillTools(
            kind: "command", name: "fix", source: ".claude/commands", tools: ["Bash(swift test)"])

        XCTAssertFalse(allowed)
        XCTAssertEqual(presenter.asked.count, 1)
        workspace.teardown()
    }

    func testAPromptReturnsWhatTheScriptTyped() {
        let presenter = ScriptedAlertPresenter([.text("  release  ")])

        XCTAssertEqual(presenter.promptForText("Name", confirm: "Save"), "release")
    }
}
