import XCTest
@testable import Umbra

/// The agent showing a file, the Gradle panels, and a command tab. No shell is started.
@MainActor
final class IDEAgentSurfaceTests: XCTestCase, @unchecked Sendable {
    private var project: URL!
    private var workspace: IDEWorkspace!

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
            project = FileManager.default.temporaryDirectory
                .appendingPathComponent("agent-surface-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.project.setRoot(project)
            workspace.bootstrap()
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            workspace.teardown()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            if let project { try? FileManager.default.removeItem(at: project) }
        }
    }

    func testShowFileFocusesAnOpenBufferWithoutReplacingItsText() async throws {
        let file = project.appendingPathComponent("src/A.java")
        let source = "class A {\n    int x;\n}\n"
        try source.write(to: file, atomically: true, encoding: .utf8)
        await workspace.openDocument(from: file)
        let host = workspace.host(for: workspace.workbench.activePaneID)
        let dirty = source + "// unsaved\n"
        host.textView.text = dirty

        try await workspace.agentBridge.agentShowFile(relativePath: "src/A.java", line: 2, column: 5)

        XCTAssertEqual(workspace.workbench.allDocuments().count, 1)
        XCTAssertEqual(host.textView.text, dirty)
        XCTAssertEqual(host.textView.selectedRange, IDEWorkspace.utf16Range(ofLine: 2, column: 5, in: dirty))
    }

    func testRevealGradleShowsTheSidebarAndTheConsole() {
        workspace.sidebar.isProjectSidebarVisible = false
        workspace.bottomPanel.isVisible = false
        workspace.bottomPanel.selectedTab = .problems

        workspace.agentBridge.agentRevealGradle()

        XCTAssertTrue(workspace.sidebar.isProjectSidebarVisible)
        XCTAssertTrue(workspace.bottomTabs.isSelected(.gradle))
        XCTAssertTrue(workspace.bottomPanel.isVisible)
    }

    func testACommandOpensItsOwnTerminalTabAndADenialNeverCreatesOne() throws {
        workspace.terminal.addTerminalTab(saveSession: false)
        let shell = try XCTUnwrap(workspace.bottomPanel.selectedTabID)
        let command = UUID()

        workspace.agentBridge.agentShowCommand(id: command, title: "echo hello from the agent tool", line: "$ echo hello from the agent tool\n")
        workspace.agentBridge.agentShowCommand(id: command, title: "echo hello from the agent tool", line: "hello\n")

        XCTAssertEqual(workspace.bottomPanel.tabs.count, 2)
        let tab = try XCTUnwrap(workspace.bottomPanel.tabs.last)
        XCTAssertNotEqual(tab.id, shell)
        XCTAssertEqual(tab.agentCommandID, command)
        XCTAssertEqual(tab.title, "echo hello from the agent tool")
        XCTAssertEqual(workspace.bottomPanel.selectedTabID, tab.id)
        XCTAssertTrue(workspace.bottomPanel.isVisible)
        XCTAssertTrue(workspace.bottomPanel.isShellSelected)
        XCTAssertEqual(workspace.takeAgentCommandFeed(tabID: tab.id), "$ echo hello from the agent tool\nhello\n")

        workspace.agentBridge.agentShowCommand(id: command, title: "echo hello from the agent tool", line: nil)
        workspace.agentBridge.agentShowCommand(id: command, title: "echo hello from the agent tool", line: "late\n")
        XCTAssertEqual(workspace.takeAgentCommandFeed(tabID: tab.id), "", "a finished command accepts nothing more")
        XCTAssertEqual(workspace.bottomPanel.tabs.count, 2)

        let session = workspace.makeSession()
        XCTAssertEqual(session.terminalTabs?.map(\.id), [shell])
        XCTAssertEqual(session.selectedTerminalTabID, shell)

        workspace.terminal.restartTerminalTab(tab.id)
        XCTAssertEqual(workspace.bottomPanel.tabs.first { $0.id == tab.id }?.restartRequestID, 0)
    }

    func testTheSessionKeepsOnlyTheSelectedShell() throws {
        workspace.terminal.addTerminalTab(saveSession: false)
        workspace.terminal.addTerminalTab(saveSession: false)
        workspace.terminal.addTerminalTab(saveSession: false)
        let ids = workspace.bottomPanel.tabs.map(\.id)
        workspace.terminal.applyTerminalLayout(.threeColumns)
        workspace.terminal.selectTerminalTab(ids[1])

        let session = workspace.makeSession()
        XCTAssertEqual(session.terminalTabs?.map(\.id), [ids[1]])
        XCTAssertEqual(session.selectedTerminalTabID, ids[1])
        XCTAssertEqual(workspace.bottomPanel.tabs.count, 3, "the window itself keeps every shell")
    }
}
