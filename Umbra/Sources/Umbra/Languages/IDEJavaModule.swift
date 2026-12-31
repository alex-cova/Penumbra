import JavaIntelligence
import Penumbra
import SwiftUI

/// Java in Umbra's chrome: the Java palette commands, the Java menu, the Java settings page
/// (which holds the Inspections tabs too), the Debug, Test Results, Hierarchy and Call Hierarchy
/// tool windows, the Run tab and the Breakpoints sidebar tab. The intelligence is
/// `JavaLanguageService`; Run and Test are
/// `IDEJavaRunProvider` (made by `makeRunProvider`), and the Gradle project, its sidebar and its console
/// are `IDEGradleProjectSystem`'s. The debugger is the workspace's (Java-only).
struct IDEJavaModule: IDELanguageModule {
    static let id = "java"
    var id: String { Self.id }

    // swiftlint:disable:next function_body_length
    func commands(for workspace: IDEWorkspace) -> [EditorCommand] {
        [
            EditorCommand(id: "app.java.buildGradleProject", title: "Build Project", group: "Java", aliases: ["Java: Build Project"],
                          action: { [weak workspace] in workspace?.buildGradleProject() }),
            EditorCommand(id: "app.java.inspectCode", title: "Java: Inspect Code…", group: "Java", menu: .inspectCode,
                          action: { [weak workspace] in workspace?.presentInspectCode(language: .java) }),
            EditorCommand(id: "app.java.runInspectionByName", title: "Java: Run Inspection by Name…", group: "Java", menu: .runInspectionByName,
                          action: { [weak workspace] in workspace?.presentRunInspectionByName(language: .java) }),
            EditorCommand(id: "app.java.runTests", title: "Java: Run Tests", group: "Java",
                          action: { [weak workspace] in workspace?.runActiveJavaTests() }),
            EditorCommand(id: "app.java.runLastConfiguration", title: "Run Last Configuration", group: "Java",
                          menu: .runLastConfiguration, aliases: ["Java: Run Last Configuration"],
                          action: { [weak workspace] in workspace?.run.runLastRunConfiguration() }),
            EditorCommand(id: "app.java.runWithCoverage", title: "Run with Coverage", group: "Java", aliases: ["Java: Run with Coverage"],
                          action: { [weak workspace] in workspace?.runInstrumented(.coverage) }),
            EditorCommand(id: "app.java.runTestsWithCoverage", title: "Run Tests with Coverage", group: "Java",
                          aliases: ["Java: Run Tests with Coverage"],
                          action: { [weak workspace] in workspace?.runTestsInstrumented(.coverage) }),
            EditorCommand(id: "app.java.clearCoverage", title: "Clear Coverage", group: "Java", aliases: ["Java: Clear Coverage"],
                          action: { [weak workspace] in workspace?.clearCoverage() }),
            EditorCommand(id: "app.java.profile", title: "Profile", group: "Java", aliases: ["Java: Profile"],
                          action: { [weak workspace] in workspace?.runInstrumented(.profile) }),
            EditorCommand(id: "app.java.profileTests", title: "Profile Tests", group: "Java", aliases: ["Java: Profile Tests"],
                          action: { [weak workspace] in workspace?.runTestsInstrumented(.profile) }),
            EditorCommand(id: "app.java.openProfilerRecording", title: "Open Profiler Recording…", group: "Java",
                          aliases: ["Java: Open Profiler Recording"],
                          action: { [weak workspace] in workspace?.chooseProfilerRecording() }),
            EditorCommand(id: "app.java.openHeapDump", title: "Java: Open Heap Dump…", group: "Java",
                          action: { [weak workspace] in workspace?.chooseHeapDump() }),
            EditorCommand(id: "app.java.editRunConfiguration", title: "Edit Run Configurations…", group: "Java",
                          aliases: ["Java: Edit Configurations"],
                          action: { [weak workspace] in workspace?.run.editRunConfiguration() }),
            EditorCommand(id: "app.java.reloadGradleProject", title: "Java: Reload Gradle Project", group: "Java",
                          action: { [weak workspace] in workspace?.reloadProject() }),
            EditorCommand(id: "app.java.showGradleOutput", title: "Java: Show Gradle Output", group: "Java",
                          action: { [weak workspace] in workspace?.showGradleOutput() }),
            EditorCommand(id: "app.java.reloadMavenProject", title: "Java: Reload Maven Project", group: "Java",
                          action: { [weak workspace] in workspace?.maven.reload() }),
            EditorCommand(id: "app.java.showMavenOutput", title: "Java: Show Maven Output", group: "Java",
                          action: { [weak workspace] in workspace?.showMavenOutput() }),
            EditorCommand(id: "app.java.showClassDiagram", title: "Java: Show Class Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showClassDiagramForActiveFile() }),
            EditorCommand(id: "app.java.showPackageDiagram", title: "Java: Show Package Class Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showClassDiagramForActivePackage() }),
            EditorCommand(id: "app.java.showProjectDiagram", title: "Java: Show Project Class Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showClassDiagramForProject() }),
            EditorCommand(id: "app.java.showGradleModuleDiagram", title: "Gradle: Show Module Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showGradleModuleDiagram() }),
            EditorCommand(id: "app.java.showGradleDependencyDiagram", title: "Gradle: Show Dependency Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showGradleDependencyDiagram() }),
            EditorCommand(id: "app.java.showMavenModuleDiagram", title: "Maven: Show Module Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showMavenModuleDiagram() }),
            EditorCommand(id: "app.java.showMavenDependencyDiagram", title: "Maven: Show Dependency Diagram", group: "Java",
                          action: { [weak workspace] in workspace?.diagrams.showMavenDependencyDiagram() })
        ]
    }

    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] {
        typealias Order = IDEToolbarItem.Order
        // Run, Debug and Stop belong to the window (`IDEWorkspace.toolbarItems`): they follow the
        // active file's run provider. The picker and the test flask stay Java's.
        var items = [IDEToolbarItem(id: "java.runConfigurations", order: Order.runConfigurations, content: .custom(AnyView(IDERunConfigurationMenu())))]
        if workspace.runEligibility.javaFileCanTest {
            items.append(.button(
                id: "java.runTests", order: Order.tests, systemImage: "flask", help: "Run Tests",
                action: { [weak workspace] in workspace?.runActiveJavaTests() }
            ))
        }
        return items
    }

    func statusItems(for workspace: IDEWorkspace) -> [IDEStatusItem] {
        guard workspace.showsJDKPicker else { return [] }
        return [IDEStatusItem(id: "java.jdk", placement: .trailing, order: 100, content: AnyView(IDEJDKStatusItem()))]
    }

    func makeRunProvider(for workspace: IDEWorkspace) -> (any IDERunProvider)? {
        IDEJavaRunProvider(host: workspace, java: workspace.javaSupport)
    }

    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] {
        var windows: [IDEToolWindow] = []
        if workspace.showsLeadingToolWindows {
            if workspace.bottomTabs.isAvailable(.debug) {
                windows.append(workspace.bottomToolWindow(
                    .debug, "ladybug", "Debug", nil, .red, .leadingBottom, order: IDEToolWindow.Order.debug
                ))
            }
            if workspace.bottomTabs.isAvailable(.testResults) {
                windows.append(workspace.bottomToolWindow(
                    .testResults, "flask", "Test Results", nil, .green, .leadingBottom, order: IDEToolWindow.Order.testResults
                ))
            }
            if workspace.showsCoverageTab {
                windows.append(workspace.bottomToolWindow(
                    .coverage, "chart.bar.doc.horizontal", "Coverage", nil, .green, .leadingBottom,
                    order: IDEToolWindow.Order.coverage
                ))
            }
            if workspace.bottomTabs.isAvailable(.typeHierarchy) {
                windows.append(workspace.bottomToolWindow(
                    .typeHierarchy, "list.bullet.indent", "Hierarchy", nil, .secondary, .leadingBottom,
                    order: IDEToolWindow.Order.typeHierarchy
                ))
            }
            if workspace.bottomTabs.isAvailable(.callHierarchy) {
                windows.append(workspace.bottomToolWindow(
                    .callHierarchy, "phone.arrow.down.left", "Call Hierarchy", nil, .secondary, .leadingBottom,
                    order: IDEToolWindow.Order.callHierarchy
                ))
            }
        }
        return windows
    }

    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution] {
        typealias Order = IDEBottomPanelTab.Order
        var tabs: [IDEBottomTabContribution] = []
        if workspace.bottomTabs.isAvailable(.run) {
            tabs.append(IDEBottomTabContribution(
                tab: .run, order: Order.run,
                item: { workspace in
                    AnyView(IDERunTabItem(
                        isSelected: workspace.bottomTabs.isSelected(.run),
                        isRunning: workspace.runs.isAnyActive,
                        onSelect: { [weak workspace] in workspace?.bottomTabs.show(.run) }
                    ))
                },
                content: { _ in AnyView(IDERunPanel()) },
                controls: { _ in AnyView(IDERunControls()) }
            ))
        }
        if workspace.bottomTabs.isAvailable(.typeHierarchy) {
            tabs.append(IDEBottomTabContribution(
                tab: .typeHierarchy, order: Order.typeHierarchy,
                item: { workspace in
                    AnyView(IDETypeHierarchyTabItem(
                        title: workspace.hierarchies.typeHierarchy.root.map { "Hierarchy · \($0.name)" } ?? "Hierarchy",
                        isSelected: workspace.bottomTabs.isSelected(.typeHierarchy),
                        onSelect: { [weak workspace] in workspace?.bottomTabs.show(.typeHierarchy) }
                    ))
                },
                content: { _ in AnyView(IDETypeHierarchyPanel()) }
            ))
        }
        if workspace.bottomTabs.isAvailable(.testResults) {
            tabs.append(IDEBottomTabContribution(
                tab: .testResults, order: Order.testResults,
                item: { workspace in
                    let results = workspace.testResults
                    let total = results.passedCount + results.failedCount + results.skippedCount
                    let title = workspace.gradle.isActive
                        ? results.gradle.tabTitle
                        : (results.isRunning ? "Tests · …" : "Tests · \(results.passedCount)/\(total)")
                    return AnyView(IDETestResultsTabItem(
                        title: title,
                        isSelected: workspace.bottomTabs.isSelected(.testResults),
                        onSelect: { [weak workspace] in workspace?.bottomTabs.show(.testResults) }
                    ))
                },
                content: { _ in AnyView(IDETestResultsPanel()) }
            ))
        }
        if workspace.showsCoverageTab {
            tabs.append(IDEBottomTabContribution(
                tab: .coverage, order: Order.coverage,
                item: { workspace in
                    let controller = workspace.coverage
                    let title: String
                    if controller.isBuilding {
                        title = "Coverage · …"
                    } else if let percent = controller.snapshot?.report.totals.lines.percent {
                        title = "Coverage · \(percent)%"
                    } else {
                        title = "Coverage"
                    }
                    return AnyView(IDECoverageTabItem(
                        title: title,
                        isSelected: workspace.bottomTabs.isSelected(.coverage),
                        onSelect: { [weak workspace] in workspace?.bottomTabs.show(.coverage) }
                    ))
                },
                content: { _ in AnyView(IDECoveragePanel()) }
            ))
        }
        if workspace.bottomTabs.isAvailable(.debug) {
            tabs.append(IDEBottomTabContribution(
                tab: .debug, order: Order.debug,
                item: { workspace in
                    AnyView(IDEDebugTabItem(
                        isSelected: workspace.bottomTabs.isSelected(.debug),
                        onSelect: { [weak workspace] in workspace?.bottomTabs.show(.debug) }
                    ))
                },
                content: { _ in AnyView(IDEDebugPanel()) }
            ))
        }
        if workspace.bottomTabs.isAvailable(.callHierarchy) {
            tabs.append(IDEBottomTabContribution(
                tab: .callHierarchy, order: Order.callHierarchy,
                item: { workspace in
                    AnyView(IDECallHierarchyTabItem(
                        title: workspace.hierarchies.callHierarchy.root.map { "Calls · \($0.name)" } ?? "Calls",
                        isSelected: workspace.bottomTabs.isSelected(.callHierarchy),
                        onSelect: { [weak workspace] in workspace?.bottomTabs.show(.callHierarchy) }
                    ))
                },
                content: { _ in AnyView(IDECallHierarchyPanel()) }
            ))
        }
        return tabs
    }

    /// Java's items in the menu bar exist for a Java file or a Gradle project, the same condition as the JDK
    /// picker: Project JDK in File, Generate and Optimize Imports in Code, the refactorings, Build, and
    /// the diagrams in Tools. Rename, Inspect Code, Reformat Code and the navigation items are the menus' own.
    func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution] {
        guard workspace.showsJDKPicker else { return [] }
        return [
            IDEMenuContribution(id: "java.jdk", menu: .file, order: 100) { ref in
                AnyView(Menu("Project JDK") { IDEJDKMenuFromRef(ref: ref) })
            },
            IDEMenuContribution(id: "java.code", menu: .code, order: 100) { ref in AnyView(IDEJavaCodeItems(ref: ref)) },
            IDEMenuContribution(id: "java.refactor", menu: .refactor, order: 100) { ref in AnyView(IDEJavaRefactorItems(ref: ref)) },
            IDEMenuContribution(id: "java.build", menu: .build, order: 100) { ref in AnyView(IDEJavaBuildItems(ref: ref)) },
            IDEMenuContribution(id: "java.diagrams", menu: .tools, order: 100) { ref in AnyView(IDEJavaDiagramItems(ref: ref)) }
        ]
    }

    var sidebarTabs: [IDESidebarTabDescriptor] {
        [
            IDESidebarTabDescriptor(
                tab: .breakpoints, title: "Breakpoints", systemImage: "circle.fill",
                order: IDESidebarTabs.Order.breakpoints,
                // The breakpoint glyph is a dot: at the size of the other icons it reads as a blob.
                iconSize: 8, iconColor: IDEAppearance.ColorToken.error, tint: .red,
                badge: { $0.debugger.breakpoints.count },
                content: { _ in AnyView(IDEBreakpointsPanel()) }
            )
        ]
    }

    var preferencePanes: [IDEPreferencesPane] {
        [IDEPreferencesPane(domain: .java) { preferences, _ in IDEPreferencesJavaPane(preferences: preferences) }]
    }
}

/// Java's items in the Code menu.
private struct IDEJavaCodeItems: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Button("Generate…", action: { workspace?.refactorings.perform(.generate) })
        Button("Generate Getter and Setter", action: { workspace?.refactorings.perform(.generateAccessors) })
        Button("Optimize Imports", action: { workspace?.refactorings.perform(.optimizeImports) })
    }
}

/// Java's items in the Refactor menu, after Rename.
private struct IDEJavaRefactorItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Button("Change Method Signature…", action: { workspace?.refactorings.perform(.changeSignature) })
        Menu("Extract") {
            Button("Variable…", action: { workspace?.refactorings.perform(.extractVariable) })
                .menuShortcut(.extractVariable, in: preset)
            Button("Field…", action: { workspace?.refactorings.perform(.extractField) })
                .menuShortcut(.extractField, in: preset)
            Button("Constant…", action: { workspace?.refactorings.perform(.extractConstant) })
                .menuShortcut(.extractConstant, in: preset)
            Button("Method…", action: { workspace?.refactorings.perform(.extractMethod) })
                .menuShortcut(.extractMethod, in: preset)
            Button("Interface…", action: { workspace?.refactorings.perform(.extractInterface) })
        }
        Divider()
        Button("Inline Variable", action: { workspace?.refactorings.perform(.inlineVariable) })
            .menuShortcut(.inlineVariable, in: preset)
        Button("Inline Method", action: { workspace?.refactorings.perform(.inlineMethod) })
        Button("Encapsulate Field", action: { workspace?.refactorings.perform(.encapsulateField) })
            .menuShortcut(.encapsulateField, in: preset)
        Divider()
        Button("Pull Up…", action: { workspace?.refactorings.perform(.pullUp) })
        Button("Push Down…", action: { workspace?.refactorings.perform(.pushDown) })
        Button("Move Members…", action: { workspace?.refactorings.perform(.moveMembers) })
        Button("Extract Superclass…", action: { workspace?.refactorings.perform(.extractSuperclass) })
        Button("Move Class…", action: { workspace?.refactorings.perform(.moveClass) })
        Button("Rename Package…", action: { workspace?.refactorings.perform(.renamePackage) })
        Button("Safe Delete", action: { workspace?.refactorings.perform(.safeDelete) })
    }
}

/// Java's items in the Build menu: the build and the Gradle and Maven projects.
private struct IDEJavaBuildItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Button("Build Project", systemImage: "hammer", action: { workspace?.buildGradleProject() })
            .disabled(!(workspace?.javaSupport.isJavaBuildActive ?? false))
        Divider()
        Button("Reload Gradle Project", action: { workspace?.reloadProject() })
            .disabled(!(workspace?.gradle.isActive ?? false))
        Button("Show Gradle Output", action: { workspace?.showGradleOutput() })
            .disabled(!(workspace?.gradle.consoleStatus.hasOutput ?? false))
        Button("Reload Maven Project", action: { workspace?.maven.reload() })
            .disabled(!(workspace?.maven.isActive ?? false) || (workspace?.gradle.isActive ?? false))
        Button("Show Maven Output", action: { workspace?.showMavenOutput() })
            .disabled(!(workspace?.maven.consoleStatus.hasOutput ?? false))
    }
}

/// Java's Diagrams submenu in the Tools menu.
private struct IDEJavaDiagramItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Menu("Diagrams") {
            Button("Show Class Diagram") { workspace?.diagrams.showClassDiagramForActiveFile() }
                .disabled(!(workspace?.diagrams.canShowClassDiagram ?? false))
            Button("Show Package Class Diagram") { workspace?.diagrams.showClassDiagramForActivePackage() }
                .disabled(workspace?.diagrams.activeJavaFileURL == nil)
            Button("Show Project Class Diagram") { workspace?.diagrams.showClassDiagramForProject() }
                .disabled(!(workspace?.diagrams.canShowClassDiagram ?? false))
            Divider()
            Button("Show Gradle Module Diagram") { workspace?.diagrams.showGradleModuleDiagram() }
                .disabled(!(workspace?.gradle.isActive ?? false))
            Button("Show Gradle Dependency Diagram") { workspace?.diagrams.showGradleDependencyDiagram() }
                .disabled(!(workspace?.gradle.isActive ?? false))
            Button("Show Maven Module Diagram") { workspace?.diagrams.showMavenModuleDiagram() }
                .disabled(!(workspace?.maven.isActive ?? false) || (workspace?.gradle.isActive ?? false))
            Button("Show Maven Dependency Diagram") { workspace?.diagrams.showMavenDependencyDiagram() }
                .disabled(!(workspace?.maven.isActive ?? false) || (workspace?.gradle.isActive ?? false))
        }
    }
}

extension IDESidebarTab {
    static let breakpoints = IDESidebarTab(rawValue: "breakpoints")
}

extension IDEBottomPanelTab {
    /// The consoles of programs started with Run.
    static let run = IDEBottomPanelTab("run")
    /// The supertype/subtype tree of the type last asked for with ⌃H.
    static let typeHierarchy = IDEBottomPanelTab("typeHierarchy")
    /// The results of the last test run.
    static let testResults = IDEBottomPanelTab("testResults")
    /// Debugger call stack and variables.
    static let debug = IDEBottomPanelTab("debug")
    /// Callers and callees of the method last asked for.
    static let callHierarchy = IDEBottomPanelTab("callHierarchy")
}

extension IDEPreferencesDomain {
    /// The Java page, which also holds the inspections (profile, filters and one group at a time).
    static let java = IDEPreferencesDomain(
        id: "java", title: "Java", symbol: "cup.and.saucer",
        searchTerms: ["jdk", "gradle", "maven", "sync", "timeout", "diagnostics", "compiler", "semantic highlighting", "parameter hints", "inlay", "gutter icons", "imports", "optimize imports", "run", "run configuration", "temporary",
                      "inspections", "warnings", "severity", "code analysis", "quick fix", "lint", "probable bugs", "redundant code", "unused", "suppress", "noinspection",
                      "intentions", "intention", "bulb", "context actions"]
            + JavaInspectionRule.allCases.map(\.title)
            + JavaIntention.all.map(\.title)
    )
}
