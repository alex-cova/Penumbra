import EditorIntelligence
import Foundation
import Penumbra
import SwiftUI
import SwiftIntelligence

/// Swift in Umbra's chrome: palette commands, Run and the gutter's play buttons through SwiftPM,
/// the symbol-palette source, and the class and target diagrams. A Swift menu shows while a Swift file is selected.
/// The index and the providers stay on `IDESwiftSupport`; the package is `IDESwiftPMProjectSystem`.
struct IDESwiftModule: IDELanguageModule {
    static let id = "swift"
    var id: String { Self.id }

    var languageServers: [IDELanguageServerDefinition] { [IDESourceKitServer.definition()] }

    private static let classDiagramPrefix = "swift:classes:"

    func commands(for workspace: IDEWorkspace) -> [EditorCommand] {
        [
            EditorCommand(
                id: "swift.showClassDiagram", title: "Swift: Show Class Diagram", group: "Swift",
                action: { [weak workspace] in workspace?.showSwiftClassDiagram() }
            ),
            EditorCommand(
                id: "swift.inspectCode", title: "Swift: Inspect Code…", group: "Swift",
                action: { [weak workspace] in workspace?.presentInspectCode(language: .swift) }
            ),
            EditorCommand(
                id: "swift.runInspectionByName", title: "Swift: Run Inspection by Name…", group: "Swift",
                action: { [weak workspace] in workspace?.presentRunInspectionByName(language: .swift) }
            ),
            EditorCommand(
                id: "swift.introduceVariable", title: "Swift: Introduce Variable…", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.extractVariable) }
            ),
            EditorCommand(
                id: "swift.inlineVariable", title: "Swift: Inline Variable", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.inlineVariable) }
            ),
            EditorCommand(
                id: "swift.changeSignature", title: "Swift: Change Function Signature…", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.changeSignature) }
            ),
            EditorCommand(
                id: "swift.extractMethod", title: "Swift: Extract Method…", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.extractMethod) }
            ),
            EditorCommand(
                id: "swift.convertIfGuard", title: "Swift: Convert Between if and guard", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.convertIfGuard) }
            ),
            EditorCommand(
                id: "swift.moveToExtension", title: "Swift: Move to Extension", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.moveToExtension) }
            ),
            EditorCommand(
                id: "swift.addExplicitType", title: "Swift: Add Explicit Type", group: "Swift",
                action: { [weak workspace] in workspace?.refactorings.performRefactoring(.addExplicitType) }
            ),
            EditorCommand(
                id: "swift.editLaunchSettings", title: "Swift: Edit Launch Settings…", group: "Swift",
                action: { [weak workspace] in workspace?.editSwiftLaunchSettings() }
            ),
            EditorCommand(
                id: "swift.runWithCoverage", title: "Swift: Run Tests with Coverage", group: "Swift",
                action: { [weak workspace] in workspace?.runTestsInstrumented(.coverage) }
            ),
            EditorCommand(
                id: "swift.profile", title: "Swift: Profile (Time Profiler)", group: "Swift",
                action: { [weak workspace] in workspace?.runInstrumented(.profile) }
            ),
            EditorCommand(
                id: "swift.toggleSwiftUIPreview", title: "Swift: Toggle SwiftUI Preview", group: "Swift",
                action: { [weak workspace] in workspace?.swiftUIPreview.toggle() }
            ),
            EditorCommand(
                id: "swift.refreshSwiftUIPreview", title: "Swift: Refresh SwiftUI Preview", group: "Swift",
                action: { [weak workspace] in
                    guard let workspace, workspace.swiftUIPreview.isVisible else { return }
                    workspace.swiftUIPreview.session?.refresh()
                }
            ),
            EditorCommand(
                id: "swiftpm.showTargets", title: "SwiftPM: Show Targets", group: "Swift",
                action: { [weak workspace] in workspace?.showSwiftPMTargets() }
            ),
            EditorCommand(
                id: "swiftpm.showPackageDependencies", title: "SwiftPM: Show Package Dependencies", group: "Swift",
                action: { [weak workspace] in
                    guard let workspace, workspace.swiftPM.isActive else { return }
                    workspace.diagrams.open(IDESwiftPMProjectSystem.resolvedPackagesDiagramRequest())
                }
            ),
            EditorCommand(
                id: "swiftpm.build", title: "SwiftPM: Build", group: "Swift",
                action: { [weak workspace] in workspace?.swiftPM.build() }
            ),
            EditorCommand(
                id: "swiftpm.test", title: "SwiftPM: Run Tests", group: "Swift",
                action: { [weak workspace] in workspace?.swiftPM.runTasks(["test"]) }
            ),
            EditorCommand(
                id: "swiftpm.resolve", title: "SwiftPM: Resolve Packages", group: "Swift",
                action: { [weak workspace] in workspace?.swiftPM.runTasks(["resolve"]) }
            )
        ]
    }

    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] {
        guard workspace.statusLanguage == "swift", workspace.swiftUIPreview.canPreview || workspace.swiftUIPreview.isVisible else { return [] }
        return [.previewToggle(
            id: "swift.preview", isVisible: workspace.swiftUIPreview.isVisible, help: "Toggle SwiftUI Preview", workspace: workspace
        )]
    }

    /// What a Swift file adds to the menu bar: the refactorings, Build ▸ Scheme and SwiftPM Targets, Run with
    /// Coverage and Profile for a SwiftPM package, the class diagram, and the SwiftUI preview. Inspect Code is
    /// Code's own item, which picks Swift for a Swift file.
    func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution] {
        guard workspace.statusLanguage == "swift" else { return [] }
        var items = [
            IDEMenuContribution(id: "swift.refactor", menu: .refactor, order: 100) { ref in AnyView(IDESwiftRefactorItems(ref: ref)) },
            IDEMenuContribution(id: "swift.build", menu: .build, order: 100) { ref in AnyView(IDESwiftBuildItems(ref: ref)) },
            IDEMenuContribution(id: "swift.run", menu: .run, order: 100) { ref in AnyView(IDESwiftRunItems(ref: ref)) },
            IDEMenuContribution(id: "swift.diagrams", menu: .tools, order: 100) { ref in AnyView(IDESwiftDiagramItems(ref: ref)) }
        ]
        if workspace.swiftUIPreview.canPreview || workspace.swiftUIPreview.isVisible {
            items.append(.previewMenuItem(id: "swift.preview", title: "SwiftUI Preview", systemImage: "swift"))
        }
        return items
    }

    func makeRunProvider(for workspace: IDEWorkspace) -> (any IDERunProvider)? {
        // Xcode first: an Xcode project in the folder runs its tests through the Xcode provider;
        // otherwise Swift files run through SwiftPM. The check reads the folder, so it holds at
        // window creation without waiting for the project sync.
        if let root = workspace.project.rootURL,
           IDEXcodeProjectModel.findProject(in: root) != nil {
            return IDEXcodeRunProvider(xcode: workspace.xcode, workspace: workspace)
        }
        return IDESwiftRunProvider(swiftPM: workspace.swiftPM, workspace: workspace)
    }

    func symbolPaletteSources(for workspace: IDEWorkspace) -> [any SearchEverywhereProvider] {
        let native = IDESwiftPaletteSource(
            index: workspace.swiftSupport.index,
            onOpen: { [weak workspace] url, range, inRightSplit in
                workspace?.openIndexedDeclaration(in: url, utf8NameRange: range, inRightSplit: inRightSplit)
            }
        )
        // SourceKit-LSP's workspace symbols while it is connected and has an answer, else the native index.
        return [IDEServerSymbolSource(
            connection: workspace.sourceKitConnection,
            fallback: native,
            onOpen: { [weak workspace] url, line, character, inRightSplit in
                workspace?.openServerSymbol(in: url, line: line, character: character, inRightSplit: inRightSplit)
            }
        )]
    }

    func loadDiagram(
        _ request: IDEDiagramRequest, settings: IDEDiagramSettings, workspace: IDEWorkspace
    ) async -> IDEDiagramLoad? {
        guard request.id.hasPrefix(Self.classDiagramPrefix) else { return nil }
        let path = String(request.id.dropFirst(Self.classDiagramPrefix.count))
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let text = workspace.openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8))
        guard let text, let parsed = SwiftAnalysis.parse(text) else {
            return IDEDiagramLoad(document: .empty(title: request.title), failure: "This Swift file could not be read.")
        }
        let document = IDESwiftDiagram.document(model: parsed.model, fileURL: url, title: request.title, settings: settings)
        let emptyMessage = document.nodes.isEmpty ? "This file declares no types." : ""
        return IDEDiagramLoad(document: document, emptyMessage: emptyMessage)
    }
}

extension IDEWorkspace {
    fileprivate func showSwiftClassDiagram() {
        guard let document = workbench.activePane.selectedDocument, document.languageIdentifier == "swift" else {
            notifications.post("This file is not Swift.", category: .general)
            return
        }
        guard let url = document.url else {
            notifications.post("Save the file before showing its class diagram.", category: .general)
            return
        }
        let standardized = url.standardizedFileURL
        diagrams.open(IDEDiagramRequest(
            id: "swift:classes:" + standardized.path,
            title: "Classes: \(standardized.lastPathComponent)",
            symbolName: "square.stack.3d.up",
            presentation: .classes
        ))
    }

    fileprivate func editSwiftLaunchSettings() {
        if let provider = runProviders.provider(IDESwiftRunProvider.self) {
            provider.editLaunchSettings(fileURL: runEligibility.runFileURL)
        } else if let provider = runProviders.provider(IDEXcodeRunProvider.self) {
            provider.editLaunchSettings(fileURL: runEligibility.runFileURL)
        } else {
            notifications.post("This folder has no Swift program to configure.", category: .general)
        }
    }

    fileprivate func showSwiftPMTargets() {
        guard swiftPM.isActive else {
            notifications.post("This folder has no Package.swift.", category: .general)
            return
        }
        diagrams.open(IDESwiftPMProjectSystem.dependenciesDiagramRequest())
    }
}

/// Swift's items in the Refactor menu.
private struct IDESwiftRefactorItems: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a stored
    /// workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    var body: some View {
        Menu("Swift") {
            Button("Introduce Variable…", action: { workspace?.refactorings.performRefactoring(.extractVariable) })
                .menuShortcut(.extractVariable, in: preset)
            Button("Inline Variable", action: { workspace?.refactorings.performRefactoring(.inlineVariable) })
                .menuShortcut(.inlineVariable, in: preset)
            Button("Change Function Signature…", action: { workspace?.refactorings.performRefactoring(.changeSignature) })
            Button("Extract Method…", action: { workspace?.refactorings.performRefactoring(.extractMethod) })
                .menuShortcut(.extractMethod, in: preset)
            Divider()
            Button("Convert Between if and guard", action: { workspace?.refactorings.performRefactoring(.convertIfGuard) })
            Button("Write Optional Binding Out or Shorten It", action: { workspace?.refactorings.performRefactoring(.optionalBindingShorthand) })
            Button("Add Explicit Type", action: { workspace?.refactorings.performRefactoring(.addExplicitType) })
            Button("Move to Extension", action: { workspace?.refactorings.performRefactoring(.moveToExtension) })
            Divider()
            Button("Inline Function", action: { workspace?.refactorings.performRefactoring(.inlineMethod) })
            Button("Extract Protocol…", action: { workspace?.refactorings.performRefactoring(.extractInterface) })
            Button("Move Type to File", action: { workspace?.refactorings.performRefactoring(.moveClass) })
            Button("Encapsulate Property", action: { workspace?.refactorings.performRefactoring(.encapsulateField) })
        }
    }
}

/// Swift's items in the Build menu: the Xcode scheme and the SwiftPM targets.
private struct IDESwiftBuildItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    /// The Xcode test scheme, when the window runs Swift through Xcode.
    @State private var schemes: [String] = []
    /// The provider's pick, mirrored so the menu redraws when it changes.
    @State private var picked: String?

    private var xcodeProvider: IDEXcodeRunProvider? {
        workspace?.runProviders.providers.first { $0 is IDEXcodeRunProvider } as? IDEXcodeRunProvider
    }

    private func pick(_ scheme: String?, in provider: IDEXcodeRunProvider) {
        provider.selectedScheme = scheme
        picked = scheme
    }

    var body: some View {
        if let provider = xcodeProvider {
            Menu("Scheme: \(picked ?? "Automatic")") {
                // Automatic: what runs or tests the target, and every saved scheme for a
                // workspace's Build.
                Toggle("Automatic", isOn: Binding(get: { picked == nil }, set: { _ in pick(nil, in: provider) }))
                Divider()
                ForEach(schemes, id: \.self) { scheme in
                    Toggle(scheme, isOn: Binding(get: { picked == scheme }, set: { _ in pick(scheme, in: provider) }))
                }
            }
            .task {
                picked = provider.selectedScheme
                schemes = await provider.schemes()
            }
        }
        Button("Show SwiftPM Targets", action: { workspace?.showSwiftPMTargets() })
    }
}

/// Swift's items in the Run menu.
private struct IDESwiftRunItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Button("Edit Launch Settings…", action: { workspace?.editSwiftLaunchSettings() })
        Button("Run Tests with Coverage", action: { workspace?.runTestsInstrumented(.coverage) })
        Button("Profile (Time Profiler)", action: { workspace?.runInstrumented(.profile) })
    }
}

/// Swift's item in the Tools ▸ Diagrams menu.
private struct IDESwiftDiagramItems: View {
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Button("Show Swift Class Diagram", action: { workspace?.showSwiftClassDiagram() })
    }
}
