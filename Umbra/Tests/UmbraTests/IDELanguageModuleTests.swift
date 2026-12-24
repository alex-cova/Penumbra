import Penumbra
import XCTest
@testable import Umbra

/// The language modules: what they contribute to the palette, Settings, the menu bar and the
/// tool-window stripe, and that moving those out of `IDEWorkspace` kept what was there.
@MainActor
final class IDELanguageModuleTests: XCTestCase {
    private func makeWorkspace() -> IDEWorkspace {
        IDEWorkspace.isSessionPersistenceEnabled = false
        return IDEWorkspace()
    }

    func testTheShippedModulesAreJavaHTTPThePreviewLanguagesTypeScriptSwiftAndPython() {
        XCTAssertEqual(
            IDELanguageModules.all.map(\.id), ["java", "spring", "http", "database", "dependency-audit", "markdown", "json", "csv", "typescript", "swift", "python", "language-servers", "hex"]
        )
        XCTAssertNotNil(IDELanguageModules.module(id: "http"))
        XCTAssertNotNil(IDELanguageModules.module(id: "swift"))
        XCTAssertNotNil(IDELanguageModules.module(id: "python"))
        XCTAssertNil(IDELanguageModules.module(id: "rust"))
    }

    func testJavaContributesItsCommandsInOrder() {
        let commands = IDEJavaModule().commands(for: makeWorkspace())
        XCTAssertEqual(commands.map(\.id), [
            "app.java.buildGradleProject", "app.java.inspectCode", "app.java.runInspectionByName",
            "app.java.runTests", "app.java.runLastConfiguration",
            "app.java.runWithCoverage", "app.java.runTestsWithCoverage", "app.java.clearCoverage",
            "app.java.profile", "app.java.profileTests", "app.java.openProfilerRecording",
            "app.java.openHeapDump",
            "app.java.editRunConfiguration", "app.java.reloadGradleProject", "app.java.showGradleOutput",
            "app.java.reloadMavenProject", "app.java.showMavenOutput",
            "app.java.showClassDiagram", "app.java.showPackageDiagram", "app.java.showProjectDiagram",
            "app.java.showGradleModuleDiagram", "app.java.showGradleDependencyDiagram",
            "app.java.showMavenModuleDiagram", "app.java.showMavenDependencyDiagram"
        ])
        XCTAssertEqual(Set(commands.map(\.group)), ["Java"])
        // What works in every project says nothing about Java; the old name still finds it.
        XCTAssertEqual(commands.first?.title, "Build Project")
        XCTAssertEqual(commands.first?.aliases, ["Java: Build Project"])
        XCTAssertEqual(commands.first { $0.id == "app.java.runTests" }?.title, "Java: Run Tests")
        XCTAssertEqual(commands.first { $0.id == "app.java.showGradleModuleDiagram" }?.title, "Gradle: Show Module Diagram")
    }

    func testHTTPContributesItsCommands() {
        let commands = IDEHTTPModule().commands(for: makeWorkspace())
        XCTAssertEqual(
            commands.map(\.id),
            ["app.http.sendRequest", "app.http.repeatRequests", "app.http.benchmark", "app.http.runAll", "app.http.copyAsCurl", "app.http.showResponse", "app.http.compareWithPrevious", "app.http.compareWithSavedFile", "app.http.copyBenchmarkMarkdown", "app.http.saveBenchmarkJSON", "app.http.saveBenchmarkCSV", "app.http.refreshGraphQLSchema"]
        )
        XCTAssertEqual(
            commands.map(\.title),
            ["HTTP: Send Request", "HTTP: Repeated Requests", "HTTP: Benchmark", "HTTP: Run All Requests", "HTTP: Copy as cURL", "HTTP: Show Response", "HTTP: Compare with Previous", "HTTP: Compare with Saved File", "HTTP: Copy Benchmark Markdown", "HTTP: Save Benchmark JSON", "HTTP: Save Benchmark CSV", "HTTP: Refresh GraphQL Schema"]
        )
        XCTAssertEqual(Set(commands.map(\.group)), ["HTTP"])
    }

    func testModuleCommandsAreInThePaletteOnce() {
        let workspace = makeWorkspace()
        let controller = CommandPaletteController(textView: makeFocusedTextView(text: "x"))
        workspace.configurePalette(controller)
        let ids = controller.commandRegistry.commands.map(\.id)
        for module in IDELanguageModules.all {
            for command in module.commands(for: workspace) {
                XCTAssertEqual(ids.filter { $0 == command.id }.count, 1, command.id)
            }
        }
        // The commands that stayed behind are still there.
        XCTAssertTrue(ids.contains("app.git.pull"))
        XCTAssertTrue(ids.contains("app.debug.resume"))
        XCTAssertTrue(ids.contains("app.toggleTerminal"))
        XCTAssertTrue(ids.contains("app.view.zoomIn"))
        // Java's group is registered where it always was, before the Edit, Git and Run groups.
        let groups = controller.commandRegistry.commands.map(\.group)
        let firstJava = groups.firstIndex(of: "Java")
        XCTAssertNotNil(firstJava)
        XCTAssertLessThan(firstJava ?? 0, groups.firstIndex(of: "Git") ?? 0)
    }

    // MARK: Menus

    /// The ids every menu of the bar holds, with the menu they are in.
    private func contributions(_ workspace: IDEWorkspace) -> [String: IDEMenuBarMenu] {
        var all: [String: IDEMenuBarMenu] = [:]
        for menu in IDEMenuBarMenu.allCases {
            for contribution in workspace.menuContributions(for: menu) { all[contribution.id] = menu }
        }
        return all
    }

    func testHTTPsToolsMenuExistsOnlyForAnHTTPFile() {
        let workspace = makeWorkspace()
        XCTAssertNil(contributions(workspace)["http.commands"])
        workspace.statusLanguage = "http"
        XCTAssertEqual(contributions(workspace)["http.commands"], .tools)
        workspace.statusLanguage = "java"
        XCTAssertNil(contributions(workspace)["http.commands"])
    }

    func testSwiftsItemsAreInRefactorBuildRunAndToolsOnlyForASwiftFile() {
        let workspace = makeWorkspace()
        XCTAssertTrue(contributions(workspace).keys.filter { $0.hasPrefix("swift.") }.isEmpty)
        workspace.statusLanguage = "swift"
        let swift = contributions(workspace).filter { $0.key.hasPrefix("swift.") && $0.key != "swift.preview" }
        XCTAssertEqual(swift, ["swift.refactor": .refactor, "swift.build": .build, "swift.run": .run, "swift.diagrams": .tools])
        workspace.statusLanguage = "java"
        XCTAssertTrue(contributions(workspace).keys.filter { $0.hasPrefix("swift.") }.isEmpty)
    }

    func testJavasItemsFollowTheJDKPickerAndNeverShowOnTheWelcomeScreen() {
        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        XCTAssertTrue(workspace.showsWelcome)
        workspace.statusLanguage = "java"
        XCTAssertTrue(contributions(workspace).keys.filter { $0.hasPrefix("java.") }.isEmpty, "the welcome screen hides them")

        workspace.bootstrap()
        workspace.newFile()
        workspace.statusLanguage = "java"
        XCTAssertTrue(workspace.showsJDKPicker)
        let java = contributions(workspace).filter { $0.key.hasPrefix("java.") }
        XCTAssertEqual(java, [
            "java.jdk": .file, "java.code": .code, "java.refactor": .refactor, "java.build": .build, "java.diagrams": .tools
        ])
    }

    func testContributionsKeepTheirOrderWithinAMenu() {
        let workspace = makeWorkspace()
        defer { workspace.teardown() }
        workspace.bootstrap()
        workspace.newFile()
        workspace.statusLanguage = "http"
        // Check Dependencies (150), HTTP (200) and Database (300) are in Tools, lowest order first.
        XCTAssertEqual(workspace.menuContributions(for: .tools).map(\.id), ["dependencyAudit.analyze", "http.commands", "database.commands"])
    }

    // MARK: Settings

    func testSettingsPagesKeepTheirOrderWithTheJavaPageBetweenProjectAndAgent() {
        let modulePages = IDELanguageModules.preferencePanes.map(\.domain)
        XCTAssertEqual(modulePages.map(\.id), ["java", "swift", "swiftUIPreview", "language-servers", "hex"])
        XCTAssertEqual(
            IDEPreferencesDomain.ordered(with: modulePages).map(\.id),
            ["general", "editor", "markdown", "saving", "appearance", "terminal", "docker", "project", "github", "privacy", "java", "swift", "swiftUIPreview", "language-servers", "hex", "agent"]
        )
        XCTAssertEqual(IDEPreferencesDomain.ordered(with: []).map(\.id), ["general", "editor", "markdown", "saving", "appearance", "terminal", "docker", "project", "github", "privacy", "agent"])
    }

    func testSettingsSearchStillFindsTheJavaPages() {
        XCTAssertTrue(IDEPreferencesDomain.java.matches("gradle"))
        XCTAssertTrue(IDEPreferencesDomain.java.matches("JDK"))
        XCTAssertTrue(IDEPreferencesDomain.java.matches("inspections"), "the inspections live on the Java page now")
        XCTAssertTrue(IDEPreferencesDomain.java.matches("unused"))
        XCTAssertTrue(IDEPreferencesDomain.java.matches("Unused Import"), "rule titles are searchable too")
        XCTAssertFalse(IDEPreferencesDomain.java.matches("zzz"))
        XCTAssertTrue(IDEPreferencesDomain.editor.showsTypePreview)
        XCTAssertFalse(IDEPreferencesDomain.java.showsTypePreview)
        XCTAssertEqual(IDEPreferencesDomain.agent, IDEPreferencesDomain.agent)
    }

    // MARK: Tool windows

    func testToolWindowOrderIsTheStripeOrderItAlwaysHad() {
        typealias Order = IDEToolWindow.Order
        let sequence = [
            Order.sidebarTabs, Order.findInFiles, Order.history, Order.debug, Order.testResults, Order.usages,
            Order.typeHierarchy, Order.callHierarchy, Order.problems, Order.terminal,
            Order.gradleSidebar, Order.gradleConsole, Order.httpResponse
        ]
        XCTAssertEqual(sequence, sequence.sorted())
        XCTAssertEqual(Set(sequence).count, sequence.count, "no two windows share a position")
    }

    func testAWindowWithNothingOpenOffersNoModuleToolWindows() {
        let workspace = makeWorkspace()
        XCTAssertTrue(workspace.languageModuleToolWindows().isEmpty)
        XCTAssertTrue(workspace.toolWindows.isEmpty, "the stripe stays hidden until a folder or file is open")
    }

    // MARK: Bottom panel tabs

    func testTheBottomTabsKeepTheirNamesAndTheStripOrder() {
        XCTAssertEqual(
            [IDEBottomPanelTab.terminal, .gradle, .http, .sourceControl, .problems, .typeHierarchy, .usages,
             .testResults, .debug, .callHierarchy, .run].map(\.id),
            ["terminal", "gradle", "http", "sourceControl", "problems", "typeHierarchy", "usages",
             "testResults", "debug", "callHierarchy", "run"]
        )
        XCTAssertEqual("\(IDEBottomPanelTab.callHierarchy)", "callHierarchy", "tool-window ids interpolate the tab")
        typealias Order = IDEBottomPanelTab.Order
        let strip = [
            Order.run, Order.gradle, Order.http, Order.problems, Order.typeHierarchy, Order.usages,
            Order.testResults, Order.debug, Order.callHierarchy, Order.sourceControl
        ]
        XCTAssertEqual(strip, strip.sorted())
        XCTAssertEqual(Set(strip).count, strip.count)
    }

    func testNoModuleTabsWhileNothingIsToShow() {
        XCTAssertTrue(makeWorkspace().languageModuleBottomTabs().isEmpty)
    }

    func testTheHTTPTabAppearsForAnHTTPFile() {
        let workspace = makeWorkspace()
        workspace.statusLanguage = "http"
        let tabs = workspace.languageModuleBottomTabs()
        XCTAssertEqual(tabs.map(\.tab), [.http])
        XCTAssertEqual(tabs.first?.order, IDEBottomPanelTab.Order.http)
        _ = tabs.first?.item(workspace)
        _ = tabs.first?.content(workspace)
    }

    func testTheHierarchyTabsComeFromTheJavaModuleOnceAskedFor() {
        let workspace = makeWorkspace()
        workspace.hierarchies.typeHierarchy.show(message: "No type at the caret")
        workspace.hierarchies.callHierarchy.show(message: "No method at the caret")
        let tabs = IDEJavaModule().bottomTabs(for: workspace)
        XCTAssertEqual(tabs.map(\.tab), [.typeHierarchy, .callHierarchy])
        XCTAssertEqual(
            workspace.languageModuleBottomTabs().map(\.tab), [.typeHierarchy, .callHierarchy],
            "HTTP adds nothing here"
        )
        workspace.hierarchies.typeHierarchy.clear()
        XCTAssertEqual(IDEJavaModule().bottomTabs(for: workspace).map(\.tab), [.callHierarchy])
    }

    // MARK: Sidebar tabs

    func testTheSidebarKeepsItsTabsInOrder() {
        XCTAssertEqual(
            IDESidebarTabs.all.map(\.tab.rawValue),
            ["explorer", "structure", "changes", "github", "breakpoints", "bookmarks", "history", "spring", "database"]
        )
        XCTAssertEqual(
            IDESidebarTabs.all.map(\.title),
            ["Explorer", "Structure", "Changes", "GitHub", "Breakpoints", "Bookmarks", "Local History", "Spring", "Database"]
        )
        XCTAssertEqual(IDESidebarTab.breakpoints.systemImage, "circle.fill")
        XCTAssertEqual(IDESidebarTabs.descriptor(for: .breakpoints)?.iconSize, 8)
        func key(_ tab: IDESidebarTab) -> String? {
            IDESidebarTabs.descriptor(for: tab)?.menuCommand.flatMap { IDEMenuShortcuts.displayString(for: $0, in: .sublime) }
        }
        XCTAssertEqual(key(.explorer), "⌘0")
        XCTAssertEqual(key(.structure), "⌘7")
        XCTAssertEqual(key(.changes), "⌃⌘G")
        XCTAssertNil(IDESidebarTabs.descriptor(for: .breakpoints)?.menuCommand)
        XCTAssertEqual(IDESidebarTabs.all.map(\.order), IDESidebarTabs.all.map(\.order).sorted())
    }

    func testOnlyTheBreakpointsTabComesFromTheJavaModule() {
        XCTAssertEqual(IDEJavaModule().sidebarTabs.map(\.tab), [.breakpoints])
        XCTAssertTrue(IDEHTTPModule().sidebarTabs.isEmpty)
        XCTAssertEqual(IDESidebarTabs.builtIn.map(\.tab.rawValue), ["explorer", "structure", "changes", "github", "bookmarks", "history"])
    }

    func testAFreshWindowOffersEveryTabButChangesWithoutARepository() {
        let workspace = makeWorkspace()
        XCTAssertEqual(workspace.sidebar.sidebarTabs.map(\.rawValue), ["explorer", "structure", "breakpoints", "bookmarks", "history", "database"])
        XCTAssertFalse(workspace.isSidebarTabAvailable(.changes))
        XCTAssertFalse(workspace.isSidebarTabAvailable(IDESidebarTab(rawValue: "mystery")))
        XCTAssertEqual(workspace.sidebar.activeSidebarTab, .explorer)
    }

    func testSavedSessionsStillDecodeTheirSidebarTabs() throws {
        let session = IDEWindowSession(sidebarTab: .breakpoints, closedSidebarTabs: [.history, .structure])
        let data = try JSONEncoder().encode(session)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"breakpoints\""), "saved as the plain string it always was")
        let decoded = try JSONDecoder().decode(IDEWindowSession.self, from: data)
        XCTAssertEqual(decoded.sidebarTab, .breakpoints)
        XCTAssertEqual(decoded.closedSidebarTabs, [.history, .structure])

        // A tab a later build no longer ships decodes, and is simply never offered.
        let legacy = try JSONDecoder().decode(IDEWindowSession.self, from: Data(json.replacingOccurrences(of: "\"breakpoints\"", with: "\"mystery\"").utf8))
        XCTAssertEqual(legacy.sidebarTab?.rawValue, "mystery")
        let workspace = makeWorkspace()
        XCTAssertFalse(workspace.sidebar.sidebarTabs.contains(IDESidebarTab(rawValue: "mystery")))
    }

    func testTheExplorerIsTheOnlyTabThatCannotBeClosed() {
        XCTAssertFalse(IDESidebarTab.explorer.isClosable)
        XCTAssertTrue(IDESidebarTab.breakpoints.isClosable)
        XCTAssertTrue(IDESidebarTab.history.isClosable)
    }
}
