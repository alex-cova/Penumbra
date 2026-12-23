import Penumbra
import SwiftUI

/// The menus of the menu bar a module can add items to, in the bar's order. The bar follows IntelliJ
/// IDEA: a language has no menu of its own, its refactorings go in Refactor, its build actions in
/// Build, its tools in Tools. SwiftUI cannot build a menu bar from a runtime list, so each of these
/// menus shows the contributions placed in it (`IDEWorkspace.menuContributions(for:)`).
enum IDEMenuBarMenu: String, CaseIterable {
    case file, edit, view, navigate, code, refactor, build, run, tools, git
}

/// Items a module adds to one of the menu bar's menus while it applies (the Java refactorings for a Java
/// file or Gradle project, HTTP's Send Request for a shown `.http` file). Built from the focused
/// window's reference, never the workspace itself: menu items outlive their window, and a stored
/// workspace would stay alive with them.
struct IDEMenuContribution: Identifiable {
    let id: String
    let menu: IDEMenuBarMenu
    /// Where it sits among the other contributions to the same menu, lowest first. Contributions with
    /// the same order keep the order their modules are listed in.
    let order: Int
    let content: @MainActor (IDEWorkspaceRef) -> AnyView

    init(id: String, menu: IDEMenuBarMenu, order: Int = 0, content: @escaping @MainActor (IDEWorkspaceRef) -> AnyView) {
        self.id = id
        self.menu = menu
        self.order = order
        self.content = content
    }
}

/// A Settings page a language module adds, in the sidebar after Project and before Agent.
/// Modules return their concrete page; the erasure into `AnyView` happens in this initializer,
/// once, so call sites never spell it.
struct IDEPreferencesPane {
    let domain: IDEPreferencesDomain
    let content: @MainActor (IDEPreferences, IDEWorkspace) -> AnyView

    init<Content: View>(domain: IDEPreferencesDomain, content: @MainActor @escaping (IDEPreferences, IDEWorkspace) -> Content) {
        self.domain = domain
        self.content = { preferences, workspace in AnyView(content(preferences, workspace)) }
    }
}

/// One button or control a module (or a project system) puts in the titlebar's action cluster.
struct IDEToolbarItem: Identifiable {
    struct Button {
        let systemImage: String
        let help: String
        var tint: Color?
        /// Drawn as the open one (a preview that is showing).
        var isActive = false
        var isEnabled = true
        let action: @MainActor () -> Void
    }

    enum Content {
        case button(Button)
        /// Anything else (the run configuration picker).
        case custom(AnyView)
    }

    let id: String
    /// Where it sits in the cluster, lowest first (``Order``).
    let order: Int
    let content: Content

    static func button(
        id: String, order: Int, systemImage: String, help: String, tint: Color? = nil,
        isActive: Bool = false, isEnabled: Bool = true, action: @escaping @MainActor () -> Void
    ) -> IDEToolbarItem {
        IDEToolbarItem(id: id, order: order, content: .button(Button(
            systemImage: systemImage, help: help, tint: tint, isActive: isActive, isEnabled: isEnabled, action: action
        )))
    }

    /// The positions of the items in the order they have always had, sparse so a module can add one
    /// between two. The close-editor-group button comes first and is the window's.
    enum Order {
        static let build = 100
        static let runConfigurations = 200
        static let run = 210
        static let debug = 220
        static let stop = 230
        static let tests = 240
        static let send = 300
        static let agentRun = 400
        static let exportPreview = 410
        static let preview = 500
    }
}

/// An item a module puts in the status bar. Each is followed by the bar's `·` separator.
struct IDEStatusItem: Identifiable {
    enum Placement {
        /// Before the problem counts (a request in flight).
        case leading
        /// After the line and column, before the syntax and encoding pickers (the JDK).
        case trailing
    }

    let id: String
    let placement: Placement
    let order: Int
    let content: AnyView
}

/// What a language adds to Umbra's chrome, beside the intelligence its `LanguageService` provides:
/// palette commands, menu-bar items, Settings pages, tool-window stripe entries, bottom and sidebar
/// tabs, toolbar buttons and status-bar items. See `docs/LANGUAGE_SUPPORT_PLAN.md`.
///
/// Modules are stateless. A language's per-window state (its `IDEJavaSupport`, its `IDEHTTPSupport`)
/// stays on the workspace, which is passed to each call, so a module never keeps a window alive.
/// Every member has a default, so a module overrides only what it has.
@MainActor
protocol IDELanguageModule {
    var id: String { get }

    /// Command palette entries. Registered for every window; a command whose language is not active
    /// decides for itself what to do when chosen.
    func commands(for workspace: IDEWorkspace) -> [EditorCommand]

    /// Tool-window stripe entries available right now. Each carries an `order` that places it among the
    /// built-in ones.
    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow]

    /// Bottom-panel tabs available right now: the strip item and the panel for each.
    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution]

    /// Left-sidebar tabs. They are offered through their descriptor's `isAvailable`.
    var sidebarTabs: [IDESidebarTabDescriptor] { get }

    /// Items for the menu bar's menus, available now. Evaluated while a menu draws, so reading the
    /// workspace's state here keeps them current; empty while the module does not apply.
    func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution]

    var preferencePanes: [IDEPreferencesPane] { get }

    /// Buttons in the titlebar's action cluster, available now. Evaluated while the toolbar draws, so
    /// reading the workspace's state here keeps the buttons current.
    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem]

    /// Status-bar items, available now.
    func statusItems(for workspace: IDEWorkspace) -> [IDEStatusItem]

    /// What makes Run, Debug and Run in Context work on this language's files: one per window, made
    /// once. The provider must hold `workspace` weakly.
    func makeRunProvider(for workspace: IDEWorkspace) -> (any IDERunProvider)?

    /// Extra rows for the Symbols tab, after Java's members. Read an index the window already holds.
    func symbolPaletteSources(for workspace: IDEWorkspace) -> [any SearchEverywhereProvider]

    /// A diagram this module knows how to draw. Nil when `request` belongs to someone else.
    func loadDiagram(_ request: IDEDiagramRequest, settings: IDEDiagramSettings, workspace: IDEWorkspace) async -> IDEDiagramLoad?

    /// Language servers this module launches once the folder is trusted.
    var languageServers: [IDELanguageServerDefinition] { get }
}

extension IDELanguageModule {
    func commands(for workspace: IDEWorkspace) -> [EditorCommand] { [] }
    func toolWindows(for workspace: IDEWorkspace) -> [IDEToolWindow] { [] }
    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution] { [] }
    func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution] { [] }
    var preferencePanes: [IDEPreferencesPane] { [] }
    var sidebarTabs: [IDESidebarTabDescriptor] { [] }
    func toolbarItems(for workspace: IDEWorkspace) -> [IDEToolbarItem] { [] }
    func statusItems(for workspace: IDEWorkspace) -> [IDEStatusItem] { [] }
    func makeRunProvider(for workspace: IDEWorkspace) -> (any IDERunProvider)? { nil }
    func symbolPaletteSources(for _: IDEWorkspace) -> [any SearchEverywhereProvider] { [] }
    func loadDiagram(
        _: IDEDiagramRequest, settings _: IDEDiagramSettings, workspace _: IDEWorkspace
    ) async -> IDEDiagramLoad? { nil }
    var languageServers: [IDELanguageServerDefinition] { [] }
}

/// The language modules of the app, in the order their pages and entries appear. The shipped ones are
/// listed here; ``register(_:)`` adds another (a test, or a language compiled into the app) and
/// ``unregister(id:)`` takes it out. Registration is compile-time and main-actor only: a window made
/// after it sees the module, and a window already open does not rebuild what it built.
@MainActor
enum IDELanguageModules {
    static let shipped: [any IDELanguageModule] = [
        IDEJavaModule(), IDESpringModule(), IDEHTTPModule(), IDEDatabaseModule(), IDEDependencyAuditModule(), IDEMarkdownModule(), IDEJSONModule(), IDECSVModule(),
        IDETypeScriptModule(), IDESwiftModule(), IDEPythonModule(), IDECatalogServersModule(), IDEHexModule()
    ]

    private(set) static var all: [any IDELanguageModule] = shipped

    /// Adds `module` after the others. A module with the same id replaces the earlier one.
    static func register(_ module: any IDELanguageModule) {
        all.removeAll { $0.id == module.id }
        all.append(module)
    }

    static func unregister(id: String) {
        all.removeAll { $0.id == id }
    }

    static func module(id: String) -> (any IDELanguageModule)? {
        all.first { $0.id == id }
    }

    static var preferencePanes: [IDEPreferencesPane] {
        all.flatMap(\.preferencePanes)
    }
}

extension IDEWorkspace {
    /// Every module's palette commands.
    func languageModuleCommands() -> [EditorCommand] {
        IDELanguageModules.all.flatMap { $0.commands(for: self) }
    }

    /// Every module's tool-window entries that are available now, and those of every active project system.
    func languageModuleToolWindows() -> [IDEToolWindow] {
        IDELanguageModules.all.flatMap { $0.toolWindows(for: self) }
            + projectSystems.systems.filter(\.isActive).flatMap { $0.toolWindows(for: self) }
    }

    /// Every module's and the active project system's toolbar buttons, plus Run, Debug and Stop,
    /// in their order. Those three follow the active file's run provider, so they are not a
    /// language module's. Their ids stay `java.run`, `java.debug` and `java.stop`.
    func toolbarItems() -> [IDEToolbarItem] {
        (IDELanguageModules.all.flatMap { $0.toolbarItems(for: self) }
            + projectSystems.systems.filter(\.isActive).flatMap { $0.toolbarItems(for: self) }
            + runToolbarItems())
            .sorted { $0.order < $1.order }
    }

    /// Run, Debug and Stop for whatever language is in front. Hidden when that file cannot run,
    /// except Stop, which stays while a run is going.
    private func runToolbarItems() -> [IDEToolbarItem] {
        typealias Order = IDEToolbarItem.Order
        let canRun = runEligibility.runFileCanRun
        let running = run.isRunActive
        guard canRun || running else { return [] }
        var items: [IDEToolbarItem] = []
        if canRun {
            items.append(.button(
                id: "java.run", order: Order.run, systemImage: "play.fill", help: run.runHelp,
                tint: IDEAppearance.ColorToken.run, action: { [weak self] in self?.run.runActiveFile() }
            ))
            let canDebug = run.runFileCanDebug
            items.append(.button(
                id: "java.debug", order: Order.debug, systemImage: "ladybug.fill", help: run.debugHelp,
                tint: canDebug ? IDEAppearance.ColorToken.run : nil, isEnabled: canDebug,
                action: { [weak self] in self?.run.debugActiveFile() }
            ))
        }
        items.append(.button(
            id: "java.stop", order: Order.stop, systemImage: "stop.fill", help: "Stop",
            tint: running ? IDEAppearance.ColorToken.error : nil, isEnabled: running,
            action: { [weak self] in self?.run.stopRunning() }
        ))
        return items
    }

    /// Every module's status-bar items for `placement`, in their order.
    func statusItems(_ placement: IDEStatusItem.Placement) -> [IDEStatusItem] {
        var items = IDELanguageModules.all.flatMap { $0.statusItems(for: self) }
        if placement == .leading, let summary = languageServerHost.summary {
            items.append(IDEStatusItem(
                id: "language-servers", placement: .leading, order: -10,
                content: AnyView(Text(summary).font(IDEAppearance.Typography.caption))
            ))
        }
        return items.filter { $0.placement == placement }.sorted { $0.order < $1.order }
    }

    /// Every module's items for `menu` that are available now, lowest `order` first; items with the
    /// same order keep their modules' order.
    func menuContributions(for menu: IDEMenuBarMenu) -> [IDEMenuContribution] {
        IDELanguageModules.all
            .flatMap { $0.menuItems(for: self) }
            .filter { $0.menu == menu }
            .enumerated()
            .sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }
            .map(\.element)
    }
}
