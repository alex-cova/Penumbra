import Penumbra
@testable import Umbra
import XCTest

/// Find Action against the menu bar: the commands that used to be reachable only through a menu.
@MainActor
final class IDEMenuPaletteTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var workspace: IDEWorkspace!
    private var controller: CommandPaletteController!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        workspace = IDEWorkspace()
        controller = CommandPaletteController(textView: makeFocusedTextView(text: "x"))
        workspace.configurePalette(controller)
    }

    override func tearDown() async throws {
        controller = nil
        workspace = nil
    }

    func testFindActionReachesTheMenusOwnCommands() {
        let titles = Set(controller.commandRegistry.commands.map(\.title))
        for title in [
            "Settings…", "New Window", "New Window Tab", "Open…", "Open Folder…", "Close Project", "Save", "Save As…", "Close Tab",
            "Toggle Bookmark", "Show Bookmarks…", "Debug: Toggle Breakpoint", "Debug: View Breakpoints", "Debug: Attach to Process…",
            "Git: Clone Repository…", "Git: Fetch", "Git: New Branch…", "Git: Stash Changes…", "Close Editor Group",
            "Terminal: Focus Pane Left", "Set Syntax: Plain Text"
        ] {
            XCTAssertTrue(titles.contains(title), title)
        }
    }

    func testMenuCommandsReplaceNothingAlreadyRegistered() {
        let added = workspace.paletteMenuCommands()
        XCTAssertEqual(Set(added.map(\.id)).count, added.count)
        let others = [
            workspace.paletteGoFileCommands(), workspace.paletteViewToggleCommands(), workspace.paletteFindHistoryCommands(),
            workspace.paletteAgentCommands(), workspace.paletteViewTerminalCommands(), workspace.paletteTerminalCommands(),
            workspace.paletteGitHubRunCommands(), workspace.paletteGitChangeCommands(), workspace.paletteViewDebugCommands(),
            workspace.languageModuleCommands()
        ].joined()
        XCTAssertTrue(Set(others.map(\.id)).isDisjoint(with: added.map(\.id)))
        XCTAssertTrue(Set(others.map(\.title)).isDisjoint(with: added.map(\.title)))
    }

    func testRepositoryCommandsWaitForARepository() {
        XCTAssertFalse(workspace.gitStatus.isRepository)
        for id in ["app.git.newBranch", "app.git.newTag", "app.git.checkoutRevision", "app.git.unstash", "app.git.fetch"] {
            controller.commandRegistry.command(id: id)?.action()
        }
        XCTAssertNil(workspace.gitStatus.sheets.current, "no prompt for a repository that is not there")
        XCTAssertFalse(workspace.bottomPanel.isVisible)
    }

    func testViewBreakpointsFromThePaletteTakesTheKeyboard() {
        controller.commandRegistry.command(id: "app.debug.viewBreakpoints")?.action()
        XCTAssertEqual(workspace.sidebar.pendingSidebarFocusTab, .breakpoints)
    }
}
