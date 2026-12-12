import Foundation
import JavaIntelligence
import Penumbra
import SwiftUI
import XCTest
@testable import Umbra

/// What the modules put in the toolbar, the status bar, the View menu and the bottom panel, and that a
/// module nobody wrote into the app's list shows up in all of them once it is registered.
@MainActor
final class IDEModuleContributionTests: XCTestCase, @unchecked Sendable {
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            IDELanguageModules.unregister(id: FakeRubyModule.id)
            IDEWorkspace.isSessionPersistenceEnabled = true
        }
        super.tearDown()
    }

    private func ids(_ items: [IDEToolbarItem]) -> [String] { items.map(\.id) }

    private func button(_ id: String, in items: [IDEToolbarItem]) -> IDEToolbarItem.Button? {
        for item in items where item.id == id {
            if case .button(let button) = item.content { return button }
        }
        return nil
    }

    func testDockerUsesTheSharedBottomPanelAndSavesItsContextPerWindow() throws {
        let workspace = IDEWorkspace()
        let other = IDEWorkspace()
        defer {
            workspace.teardown()
            other.teardown()
        }
        workspace.bootstrap()
        other.bootstrap()
        workspace.newFile()
        workspace.terminal.addTerminalTab(saveSession: false)
        let terminalID = try XCTUnwrap(workspace.bottomPanel.selectedTabID)
        let toolIDs = workspace.toolWindows.map(\.id)
        let terminalIndex = try XCTUnwrap(toolIDs.firstIndex(of: "terminal"))
        XCTAssertEqual(toolIDs.dropFirst(terminalIndex + 1).first, "docker")

        workspace.setToolWindow("docker", open: true)
        XCTAssertTrue(workspace.bottomTabs.isToolWindowOpen(.docker))
        workspace.terminal.toggleBottomPanelExpanded()
        XCTAssertTrue(workspace.bottomPanel.isExpanded)
        workspace.setToolWindow("terminal", open: true)
        XCTAssertTrue(workspace.bottomTabs.isToolWindowOpen(.terminal))
        XCTAssertEqual(workspace.bottomPanel.selectedTabID, terminalID)

        workspace.selectDockerContext("desktop-linux")
        other.selectDockerContext("test-ssh")
        let firstSession = try JSONEncoder().encode(workspace.makeSession())
        let secondSession = try JSONEncoder().encode(other.makeSession())
        XCTAssertEqual(try JSONDecoder().decode(IDEWindowSession.self, from: firstSession).dockerContext, "desktop-linux")
        XCTAssertEqual(try JSONDecoder().decode(IDEWindowSession.self, from: secondSession).dockerContext, "test-ssh")
    }

    // MARK: Toolbar

    func testAFileOfNoParticularLanguageGetsOnlyTheRunConfigurationPicker() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "swift"
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations"])
    }

    func testAMarkdownFileGetsItsPreviewButtonAndTheExportOnceThePreviewShows() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "markdown"
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "markdown.preview"])
        let toggle = button("markdown.preview", in: workspace.toolbarItems())
        XCTAssertEqual(toggle?.systemImage, "play.fill")
        XCTAssertEqual(toggle?.help, "Toggle Markdown Preview")
        XCTAssertEqual(toggle?.isActive, false)

        workspace.previews.isMarkdownVisible = true
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "markdown.exportPDF", "markdown.preview"])
        XCTAssertEqual(button("markdown.preview", in: workspace.toolbarItems())?.systemImage, "stop.fill")
        XCTAssertEqual(button("markdown.preview", in: workspace.toolbarItems())?.isActive, true)
    }

    func testAMermaidFileGetsAMermaidPreviewButton() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "mermaid"
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "markdown.preview"])
        XCTAssertEqual(button("markdown.preview", in: workspace.toolbarItems())?.help, "Toggle Mermaid Preview")
        XCTAssertEqual(button("markdown.preview", in: workspace.toolbarItems())?.isActive, false)

        workspace.previews.isMarkdownVisible = true
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "markdown.exportPDF", "markdown.preview"])
        XCTAssertEqual(button("markdown.exportPDF", in: workspace.toolbarItems())?.help, "Export Mermaid Preview to PDF")
    }

    func testJSONAndCSVEachGetTheirOwnToggle() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "json"
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "json.diagram"])
        XCTAssertEqual(button("json.diagram", in: workspace.toolbarItems())?.help, "Toggle JSON Diagram")
        workspace.previews.isJSONDiagramVisible = true
        XCTAssertEqual(button("json.diagram", in: workspace.toolbarItems())?.isActive, true)

        for language in ["csv", "tsv"] {
            workspace.statusLanguage = language
            XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "csv.table"], language)
            XCTAssertEqual(button("csv.table", in: workspace.toolbarItems())?.help, "Toggle CSV Table")
        }
    }

    func testAJavaFileThatCanRunGetsRunDebugStopAndTestsInTheOldOrder() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "java"
        workspace.runEligibility.runFileCanRun = true
        workspace.runEligibility.javaFileCanTest = true
        let items = workspace.toolbarItems()
        XCTAssertEqual(ids(items), ["java.runConfigurations", "java.run", "java.debug", "java.stop", "java.runTests"])
        XCTAssertEqual(button("java.run", in: items)?.help, "Run Java file")
        XCTAssertEqual(button("java.debug", in: items)?.isEnabled, false, "Debugging needs a Gradle project")
        XCTAssertEqual(button("java.stop", in: items)?.isEnabled, false, "Nothing is running")
        XCTAssertEqual(button("java.runTests", in: items)?.help, "Run Tests")
    }

    func testStopStaysWhileSomethingRunsEvenInAFileThatCannotRun() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "markdown"
        let session = IDERunSession(configurationID: UUID(), title: "Main", providerID: "java")
        workspace.runs.add(session)
        XCTAssertTrue(workspace.run.isRunActive)
        let stop = button("java.stop", in: workspace.toolbarItems())
        XCTAssertEqual(stop?.isEnabled, true)
        XCTAssertNotNil(stop?.tint)
        session.stop()
    }

    func testTheHTTPSendButtonNeedsARequestAtTheCaret() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "http"
        XCTAssertNil(button("http.send", in: workspace.toolbarItems()))
        workspace.runEligibility.httpFileCanSend = true
        XCTAssertEqual(button("http.send", in: workspace.toolbarItems())?.help, "Send HTTP Request")
        workspace.statusLanguage = "java"
        XCTAssertNil(button("http.send", in: workspace.toolbarItems()))
    }

    func testItemsAreInTheirDeclaredOrderWhateverTheModulesOrder() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "markdown"
        workspace.previews.isMarkdownVisible = true
        workspace.runEligibility.runFileCanRun = true
        let orders = workspace.toolbarItems().map(\.order)
        XCTAssertEqual(orders, orders.sorted())
    }

    // MARK: Status bar

    func testTheJDKPickerIsATrailingItemWhileAJavaFileIsOpen() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.bootstrap()
        workspace.newFile()
        XCTAssertFalse(workspace.showsWelcome)
        workspace.statusLanguage = "java"
        XCTAssertEqual(workspace.statusItems(.trailing).map(\.id), ["java.jdk"])
        XCTAssertTrue(workspace.statusItems(.leading).isEmpty)
        workspace.statusLanguage = "markdown"
        XCTAssertTrue(workspace.statusItems(.trailing).isEmpty)
    }

    func testNoHTTPStatusItemUnlessARequestIsInFlight() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "http"
        XCTAssertTrue(workspace.statusItems(.leading).isEmpty)
    }

    // MARK: View menu

    func testRunMarkdownWithAgentIsAlwaysInTheViewMenuAndThePreviewOnlyForItsLanguages() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "java"
        XCTAssertEqual(workspace.menuContributions(for: .view).map(\.id), ["markdown.runWithAgent"])
        workspace.statusLanguage = "markdown"
        XCTAssertEqual(workspace.menuContributions(for: .view).map(\.id), ["markdown.runWithAgent", "markdown.preview", "markdown.previewSideBySide"])
        workspace.statusLanguage = "mermaid"
        XCTAssertEqual(workspace.menuContributions(for: .view).map(\.id), ["markdown.runWithAgent", "markdown.preview", "markdown.previewSideBySide"])
        workspace.statusLanguage = "json"
        XCTAssertEqual(workspace.menuContributions(for: .view).map(\.id), ["markdown.runWithAgent", "json.diagram"])
        workspace.statusLanguage = "tsv"
        XCTAssertEqual(workspace.menuContributions(for: .view).map(\.id), ["markdown.runWithAgent", "csv.table"])
    }

    // MARK: Bottom tabs

    func testSelectingATabIsOneCallForEveryTab() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        XCTAssertFalse(workspace.bottomPanel.isVisible)
        workspace.bottomTabs.show(.problems)
        XCTAssertFalse(workspace.bottomPanel.isVisible, "Problems belongs to a project: no folder, no tab")
        workspace.project.setRoot(FileManager.default.temporaryDirectory)
        workspace.bottomTabs.show(.problems)
        XCTAssertTrue(workspace.bottomPanel.isVisible, "Showing a tab reveals the panel")
        XCTAssertTrue(workspace.bottomTabs.isSelected(.problems))
        XCTAssertFalse(workspace.bottomTabs.isSelected(.usages))

        workspace.bottomTabs.deselect(.usages)
        XCTAssertTrue(workspace.bottomTabs.isSelected(.problems), "Closing another tab leaves this one")
        workspace.bottomTabs.deselect(.problems)
        XCTAssertTrue(workspace.bottomPanel.isShellSelected, "The shell takes over")
    }

    func testChoosingAShellLeavesAnyReadOnlyTab() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.bottomTabs.show(.problems)
        workspace.terminal.addTerminalTab(saveSession: false)
        XCTAssertTrue(workspace.bottomPanel.isShellSelected)

        workspace.bottomTabs.show(.usages)
        let first = workspace.bottomPanel.tabs[0].id
        workspace.terminal.selectTerminalTab(first)
        XCTAssertTrue(workspace.bottomPanel.isShellSelected)
    }

    func testTheRunGradleAndHTTPTabsBringTheirOwnHeaderControls() {
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "http"
        workspace.runs.add(IDERunSession(configurationID: UUID(), title: "Main", providerID: "java"))
        let tabs = workspace.languageModuleBottomTabs()
        XCTAssertNotNil(tabs.first { $0.tab == .run }?.controls)
        XCTAssertNotNil(tabs.first { $0.tab == .http }?.controls)
        XCTAssertEqual(tabs.first { $0.tab == .run }?.staysWhenLastShellCloses, false)
    }

    // MARK: A module the app was not built with

    @MainActor
    private final class RubyRunProvider: IDERunProvider {
        let id = "ruby"
        let languageIdentifiers: Set<String> = ["ruby"]
        var hasActiveWork: Bool { false }
        func canRun(_ document: IDERunDocument) -> Bool { true }
        func canDebug(fileURL: URL?) -> Bool { false }
        func runHelp(fileURL: URL?) -> String { "Run ruby" }
        func debugHelp(fileURL: URL?, canRun: Bool) -> String { "No debugger" }
        func run(_ document: IDERunDocument, mode: IDERunMode) {}
        func runInContext(_ document: IDERunDocument, mode: IDERunMode) async -> Bool { false }
        func rerun(_ session: IDERunSession) {}
        func stop() {}
    }

    private struct FakeRubyModule: IDELanguageModule {
        static let id = "ruby"
        var id: String { Self.id }
        static let tab = IDEBottomPanelTab("ruby")
        static let sidebar = IDESidebarTab(rawValue: "ruby")
        static let page = IDEPreferencesDomain(id: "ruby", title: "Ruby", symbol: "diamond", searchTerms: ["gem", "bundler"])

        func commands(for workspace: IDEWorkspace) -> [EditorCommand] {
            [EditorCommand(id: "app.ruby.irb", title: "Ruby: Open IRB", group: "Ruby", action: {})]
        }

        func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] {
            [IDEToolWindow(
                id: "ruby", systemImage: "diamond", title: "Ruby", shortcut: nil, tint: .red, placement: .trailingTop,
                isOpen: false, toggle: {}, order: 450
            )]
        }

        func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution] {
            [IDEBottomTabContribution(
                tab: Self.tab, order: 15, item: { _ in AnyView(Text("Ruby")) }, content: { _ in AnyView(EmptyView()) },
                controls: { _ in AnyView(Text("controls")) }, staysWhenLastShellCloses: true
            )]
        }

        var sidebarTabs: [IDESidebarTabDescriptor] {
            [IDESidebarTabDescriptor(
                tab: Self.sidebar, title: "Gems", systemImage: "diamond", order: 35, content: { _ in AnyView(EmptyView()) }
            )]
        }

        var preferencePanes: [IDEPreferencesPane] {
            [IDEPreferencesPane(domain: Self.page) { _, _ in EmptyView() }]
        }

        func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] {
            guard workspace.statusLanguage == "ruby" else { return [] }
            return [.button(id: "ruby.irb", order: 260, systemImage: "terminal", help: "Open IRB", action: {})]
        }

        func statusItems(for workspace: IDEWorkspace) -> [IDEStatusItem] {
            guard workspace.statusLanguage == "ruby" else { return [] }
            return [IDEStatusItem(id: "ruby.version", placement: .trailing, order: 50, content: AnyView(Text("ruby 3.4")))]
        }

        /// Items in two of the bar's menus: the way a language adds to the menu bar is placing items in
        /// the menus that exist (Tools here), not a menu of its own.
        func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution] {
            var items = [IDEMenuContribution(id: "ruby.rdoc", menu: .view) { _ in AnyView(EmptyView()) }]
            if workspace.statusLanguage == "ruby" {
                items.append(IDEMenuContribution(id: "ruby.tools", menu: .tools) { _ in AnyView(EmptyView()) })
            }
            return items
        }

        func makeRunProvider(for workspace: IDEWorkspace) -> (any IDERunProvider)? {
            RubyRunProvider()
        }
    }

    func testARegisteredModuleReachesEveryContributionPoint() {
        IDELanguageModules.register(FakeRubyModule())
        XCTAssertEqual(IDELanguageModules.all.map(\.id).last, "ruby", "A new module goes after the shipped ones")

        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "ruby"

        // Palette.
        let controller = CommandPaletteController(textView: makeFocusedTextView(text: "x"))
        workspace.configurePalette(controller)
        XCTAssertEqual(controller.commandRegistry.commands.filter { $0.id == "app.ruby.irb" }.count, 1)
        // Tool window stripe and bottom panel.
        XCTAssertTrue(workspace.toolWindows.contains { $0.id == "ruby" })
        let contribution = workspace.languageModuleBottomTabs().first { $0.tab == FakeRubyModule.tab }
        XCTAssertNotNil(contribution)
        XCTAssertNotNil(contribution?.controls)
        workspace.bottomTabs.show(FakeRubyModule.tab)
        XCTAssertTrue(workspace.bottomTabs.isSelected(FakeRubyModule.tab))
        XCTAssertTrue(workspace.bottomTabs.isToolWindowOpen(FakeRubyModule.tab))
        // Closing the last shell keeps the panel on a tab that asked to stay.
        workspace.terminal.addTerminalTab(saveSession: false)
        XCTAssertTrue(workspace.bottomPanel.isShellSelected)
        workspace.terminal.closeTerminalTab(workspace.bottomPanel.tabs[0].id)
        XCTAssertTrue(workspace.bottomTabs.isSelected(FakeRubyModule.tab))
        XCTAssertTrue(workspace.bottomPanel.isVisible)
        // Left sidebar.
        XCTAssertEqual(IDESidebarTabs.descriptor(for: FakeRubyModule.sidebar)?.title, "Gems")
        XCTAssertTrue(workspace.isSidebarTabAvailable(FakeRubyModule.sidebar))
        XCTAssertEqual(IDESidebarTabs.all.map(\.order), IDESidebarTabs.all.map(\.order).sorted())
        // Settings.
        XCTAssertTrue(IDELanguageModules.preferencePanes.contains { $0.domain == FakeRubyModule.page })
        XCTAssertTrue(IDEPreferencesDomain.ordered(with: IDELanguageModules.preferencePanes.map(\.domain)).contains(FakeRubyModule.page))
        XCTAssertTrue(FakeRubyModule.page.matches("bundler"))
        // Menu bar.
        XCTAssertTrue(workspace.menuContributions(for: .tools).contains { $0.id == "ruby.tools" })
        // Toolbar, status bar, View menu.
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations", "ruby.irb"])
        XCTAssertEqual(workspace.statusItems(.trailing).map(\.id), ["ruby.version"])
        XCTAssertTrue(workspace.menuContributions(for: .view).contains { $0.id == "ruby.rdoc" })
        // Run.
        XCTAssertTrue(workspace.runProviders.provider(forLanguage: "ruby") is RubyRunProvider)
        XCTAssertNil(workspace.runProviders.provider(forLanguage: "rust"))
        XCTAssertNotNil(workspace.runProviders.provider(forLanguage: "swift"), "Swift's own provider is still there")
    }

    func testAnUnregisteredModuleLeavesNothingBehind() {
        IDELanguageModules.register(FakeRubyModule())
        IDELanguageModules.unregister(id: FakeRubyModule.id)

        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.statusLanguage = "ruby"
        XCTAssertEqual(
            IDELanguageModules.all.map(\.id), ["java", "spring", "http", "database", "dependency-audit", "markdown", "json", "csv", "typescript", "swift", "python", "language-servers", "hex"]
        )
        XCTAssertNil(IDESidebarTabs.descriptor(for: FakeRubyModule.sidebar))
        XCTAssertFalse(workspace.languageModuleBottomTabs().contains { $0.tab == FakeRubyModule.tab })
        XCTAssertEqual(ids(workspace.toolbarItems()), ["java.runConfigurations"])
        XCTAssertNil(workspace.runProviders.provider(forLanguage: "ruby"))
        XCTAssertFalse(IDEMenuBarMenu.allCases.contains { menu in
            workspace.menuContributions(for: menu).contains { $0.id.hasPrefix("ruby.") }
        })
    }

    func testRegisteringAnIdTwiceReplacesTheEarlierModule() {
        IDELanguageModules.register(FakeRubyModule())
        IDELanguageModules.register(FakeRubyModule())
        XCTAssertEqual(IDELanguageModules.all.filter { $0.id == "ruby" }.count, 1)
    }
}
