import Foundation
@testable import Umbra
import XCTest

/// The Git workspace's window mode, its controller and the layout it remembers per repository.
@MainActor
final class IDEGitWorkspaceTests: XCTestCase, @unchecked Sendable {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
            suiteName = "IDEGitWorkspaceTests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suiteName)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = true
            defaults.removePersistentDomain(forName: suiteName)
        }
        super.tearDown()
    }

    private func makeWorkspace() -> IDEWorkspace {
        let workspace = IDEWorkspace()
        workspace.bootstrap()
        return workspace
    }

    // MARK: - Layout state

    func testLayoutStateRoundTripsAndClampsWidths() {
        var state = IDEGitWorkspaceLayoutState()
        state.destination = .stashes
        state.sidebarWidth = 9_000
        state.inspectorWidth = 1
        state.showsInspector = false
        state.selectedCommit = "abc123"
        state.save(repositoryKey: "k", defaults: defaults)

        let loaded = IDEGitWorkspaceLayoutState.load(repositoryKey: "k", defaults: defaults)
        XCTAssertEqual(loaded.destination, .stashes)
        XCTAssertEqual(loaded.sidebarWidth, IDEGitWorkspaceLayoutState.sidebarRange.upperBound)
        XCTAssertEqual(loaded.inspectorWidth, IDEGitWorkspaceLayoutState.inspectorRange.lowerBound)
        XCTAssertFalse(loaded.showsInspector)
        XCTAssertEqual(loaded.selectedCommit, "abc123")
    }

    func testAnUnknownOrDamagedLayoutIsTheDefault() {
        XCTAssertEqual(IDEGitWorkspaceLayoutState.load(repositoryKey: "none", defaults: defaults), IDEGitWorkspaceLayoutState())
        defaults.set(Data("not json".utf8), forKey: IDEGitWorkspaceLayoutState.defaultsKey(repositoryKey: "bad"))
        XCTAssertEqual(IDEGitWorkspaceLayoutState.load(repositoryKey: "bad", defaults: defaults), IDEGitWorkspaceLayoutState())
    }

    func testEachRepositoryKeepsItsOwnLayout() {
        let controller = IDEGitWorkspaceController(defaults: defaults)
        controller.loadLayout(repositoryKey: "a")
        controller.destination = .changes
        controller.sidebarWidth = 300

        controller.loadLayout(repositoryKey: "b")
        XCTAssertEqual(controller.destination, .history, "a repository nobody saved for starts from the default")
        XCTAssertEqual(controller.sidebarWidth, IDEGitWorkspaceLayoutState.defaultSidebarWidth)

        controller.loadLayout(repositoryKey: "a")
        XCTAssertEqual(controller.destination, .changes)
        XCTAssertEqual(controller.sidebarWidth, 300)
    }

    func testLoadingALayoutDoesNotWriteItBack() {
        let controller = IDEGitWorkspaceController(defaults: defaults)
        controller.loadLayout(repositoryKey: "fresh")
        XCTAssertNil(defaults.data(forKey: IDEGitWorkspaceLayoutState.defaultsKey(repositoryKey: "fresh")))
        controller.showsSidebar = false
        XCTAssertNotNil(defaults.data(forKey: IDEGitWorkspaceLayoutState.defaultsKey(repositoryKey: "fresh")))
    }

    func testSelectionReplacesTheSetUnlessAsked() {
        let controller = IDEGitWorkspaceController(defaults: defaults)
        controller.select(commit: "a")
        controller.select(commit: "b", replacingSelection: false)
        XCTAssertEqual(controller.selectedCommitHash, "b")
        XCTAssertEqual(controller.selectedCommitHashes, ["a"])
        controller.select(commit: nil)
        XCTAssertTrue(controller.selectedCommitHashes.isEmpty)
    }

    // MARK: - Window mode

    func testGitModeCoversTheEditorAndLeavingGoesBack() {
        let workspace = makeWorkspace()
        workspace.mode.showGitMode()
        XCTAssertTrue(workspace.mode.isGitMode)
        XCTAssertTrue(workspace.isEditorCoveredByOverlay, "the hidden editor leaves the key-view loop")

        workspace.mode.toggleGitMode()
        XCTAssertEqual(workspace.mode.current, .editor)
        XCTAssertFalse(workspace.isEditorCoveredByOverlay)
    }

    func testLeaveGitModeForEditorOnlyActsInGitMode() {
        let workspace = makeWorkspace()
        workspace.mode.showGitMode()
        workspace.mode.leaveGitModeForEditor()
        XCTAssertEqual(workspace.mode.current, .editor)
        // Safe to call again, and from the other modes it does nothing.
        workspace.mode.leaveGitModeForEditor()
        workspace.mode.showAIMode()
        workspace.mode.leaveGitModeForEditor()
        XCTAssertTrue(workspace.mode.isAIMode)
    }

    func testShowingGitModeFromTerminalModeLeavesTheTerminalCover() {
        let workspace = makeWorkspace()
        workspace.mode.showTerminalMode()
        workspace.mode.showGitMode()
        XCTAssertTrue(workspace.mode.isGitMode)
        XCTAssertFalse(workspace.mode.isTerminalMode)
    }

    func testTheWorkspaceIsNotOfferedWithoutARepositoryOrTheSetting() {
        let workspace = makeWorkspace()
        // No folder is open, so there is no repository to show, whatever the setting says.
        XCTAssertFalse(workspace.gitWorkspace.hasRepository)
        workspace.gitWorkspace.show()
        XCTAssertEqual(workspace.mode.current, .editor)
        workspace.gitWorkspace.toggle()
        XCTAssertEqual(workspace.mode.current, .editor)
    }

    func testTheWindowModeDecodesAnUnknownValueAsNothing() throws {
        struct Holder: Decodable {
            var mode: IDEWindowMode?
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                mode = try? container.decodeIfPresent(IDEWindowMode.self, forKey: .mode)
            }
            enum CodingKeys: String, CodingKey { case mode }
        }
        XCTAssertEqual(try JSONDecoder().decode(Holder.self, from: Data(#"{"mode":"git"}"#.utf8)).mode, .git)
        XCTAssertNil(try JSONDecoder().decode(Holder.self, from: Data(#"{"mode":"hologram"}"#.utf8)).mode)
    }

    // MARK: - Refs generation

    func testRefsGenerationMovesOnlyWhenRefsMayHave() {
        let status = IDEGitStatusModel()
        let before = status.refsGeneration
        status.noteRefsChanged()
        XCTAssertEqual(status.refsGeneration, before &+ 1)
    }
}
