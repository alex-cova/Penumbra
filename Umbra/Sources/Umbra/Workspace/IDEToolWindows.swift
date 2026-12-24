import Penumbra

/// One tool window as the stripe and the Recent Files (⌘E) sidebar both show it. Built fresh from
/// the workspace's state, so only the tool windows available right now are listed.
struct IDEToolWindow: Identifiable {
    enum Placement {
        case leadingTop
        case leadingBottom
        case trailingTop
        case trailingBottom
    }

    let id: String
    let systemImage: String
    let title: String
    /// Menu shortcut, shown beside the Recent Files sidebar row.
    let shortcut: String?
    let tint: PaletteIcon.Tint
    let placement: Placement
    let isOpen: Bool
    let toggle: () -> Void
    /// Where it sits in the list the stripe and Recent Files show, lowest first. A module's windows
    /// slot in among the built-in ones by this number (see ``Order``).
    var order = 0
    /// Moves the keyboard into the window when it is already open. Nil where opening is all there is.
    var focus: (() -> Void)?

    /// The positions of the windows in the order the stripe has always shown them. Sparse, so a
    /// module can add one between two others.
    enum Order {
        static let sidebarTabs = 100
        static let findInFiles = 200
        static let history = 300
        static let debug = 310
        static let testResults = 320
        static let coverage = 325
        static let usages = 330
        static let typeHierarchy = 340
        static let callHierarchy = 350
        static let problems = 360
        static let terminal = 370
        static let docker = 375
        static let gradleSidebar = 400
        static let mavenSidebar = 405
        static let gradleConsole = 410
        static let mavenConsole = 412
        static let npmConsole = 415
        static let swiftPMConsole = 416
        static let xcodeConsole = 417
        static let httpResponse = 420
        static let databaseResults = 425
    }
}

/// One built-in bottom-panel tool window as the stripe shows it: the single table the stripe
/// builds from, so a bottom window's title, icon, shortcut and order are defined once here
/// (the sidebar's tabs likewise come from `IDESidebarTabDescriptor`).
struct IDEBottomToolWindowDescriptor {
    let tab: IDEBottomPanelTab
    let systemImage: String
    let title: String
    /// The menu item that toggles the window, whose key is shown beside it.
    let menuCommand: IDEMenuCommand?
    let tint: PaletteIcon.Tint
    /// Stripe order (`IDEToolWindow.Order`), not the bottom strip's own order.
    let order: Int
    let isAvailable: @MainActor (IDEWorkspace) -> Bool

    static let builtIn: [IDEBottomToolWindowDescriptor] = [
        IDEBottomToolWindowDescriptor(
            tab: .sourceControl, systemImage: "clock.arrow.circlepath", title: "Git History",
            menuCommand: nil, tint: .green, order: IDEToolWindow.Order.history,
            isAvailable: { $0.bottomTabs.isAvailable(.sourceControl) }
        ),
        IDEBottomToolWindowDescriptor(
            tab: .usages, systemImage: "text.magnifyingglass", title: "Usages",
            menuCommand: nil, tint: .secondary, order: IDEToolWindow.Order.usages,
            isAvailable: { $0.bottomTabs.isAvailable(.usages) }
        ),
        IDEBottomToolWindowDescriptor(
            tab: .problems, systemImage: "exclamationmark.triangle", title: "Problems",
            menuCommand: .toggleProblems, tint: .orange, order: IDEToolWindow.Order.problems,
            isAvailable: { $0.bottomTabs.isAvailable(.problems) }
        ),
        IDEBottomToolWindowDescriptor(
            tab: .terminal, systemImage: "terminal", title: "Terminal",
            menuCommand: .toggleTerminal, tint: .secondary, order: IDEToolWindow.Order.terminal,
            isAvailable: { _ in true }
        ),
        IDEBottomToolWindowDescriptor(
            tab: .docker, systemImage: "shippingbox", title: "Docker",
            menuCommand: nil, tint: .secondary, order: IDEToolWindow.Order.docker,
            isAvailable: { _ in true }
        ),
    ]
}

extension IDEWorkspace {
    /// Whether the leading stripe shows at all: it stays hidden until a folder or a file is open.
    var showsLeadingToolWindows: Bool { hasOpenProject || hasOpenDocuments }

    /// Available tool windows in stripe order (leading top, leading bottom, trailing): the built-in
    /// ones and the language modules', merged by ``IDEToolWindow/order``.
    var toolWindows: [IDEToolWindow] {
        var windows: [IDEToolWindow] = []
        if showsLeadingToolWindows {
            for (index, tab) in sidebar.sidebarTabs.enumerated() {
                windows.append(sidebarToolWindow(tab, order: IDEToolWindow.Order.sidebarTabs + index))
            }
            windows.append(IDEToolWindow(
                id: "find", systemImage: "magnifyingglass", title: "Find in Files",
                shortcut: IDEMenuShortcuts.displayString(for: .findInFiles),
                tint: .secondary, placement: .leadingTop, isOpen: findInFiles.isVisible, toggle: toggleFindInFiles,
                order: IDEToolWindow.Order.findInFiles, focus: showFindInFiles
            ))
            for descriptor in IDEBottomToolWindowDescriptor.builtIn where descriptor.isAvailable(self) {
                windows.append(bottomToolWindow(
                    descriptor.tab, descriptor.systemImage, descriptor.title,
                    descriptor.menuCommand.flatMap { IDEMenuShortcuts.displayString(for: $0) },
                    descriptor.tint, .leadingBottom, order: descriptor.order
                ))
            }
        }
        windows.append(contentsOf: languageModuleToolWindows())
        return windows.enumerated()
            .sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }
            .map(\.element)
    }

    /// Opens (`true`) or hides (`false`) a tool window; no-op when it is no longer available. Unlike
    /// the stripe buttons, choosing an open tool window keeps it open and moves the keyboard into it.
    func setToolWindow(_ id: String, open: Bool) {
        guard let window = toolWindows.first(where: { $0.id == id }) else { return }
        if window.isOpen != open {
            window.toggle()
        } else if open {
            window.focus?()
        }
    }

    /// The sidebar's tabs are tool windows too: open while the sidebar is showing that tab.
    private func sidebarToolWindow(_ tab: IDESidebarTab, order: Int) -> IDEToolWindow {
        let descriptor = IDESidebarTabs.descriptor(for: tab)
        return IDEToolWindow(
            id: tab == .explorer ? "explorer" : tab.rawValue, systemImage: tab.systemImage, title: tab.title,
            shortcut: descriptor?.menuCommand.flatMap { IDEMenuShortcuts.displayString(for: $0) },
            tint: descriptor?.tint ?? .secondary, placement: .leadingTop,
            isOpen: sidebar.showsSidebar && sidebar.activeSidebarTab == tab,
            toggle: { [weak self] in self?.sidebar.toggleSidebarTab(tab) },
            order: order,
            // `focus:` keeps its label like the arguments above it.
            // swiftlint:disable:next trailing_closure
            focus: { [weak self] in self?.sidebar.showAndFocusSidebarTab(tab) }
        )
    }

    /// A stripe entry that toggles bottom-panel tab `tab`. Also how a language module adds its tabs.
    func bottomToolWindow(
        _ tab: IDEBottomPanelTab,
        _ systemImage: String,
        _ title: String,
        _ shortcut: String?,
        _ tint: PaletteIcon.Tint,
        _ placement: IDEToolWindow.Placement,
        order: Int
    ) -> IDEToolWindow {
        IDEToolWindow(
            id: "\(tab)", systemImage: systemImage, title: title, shortcut: shortcut, tint: tint,
            placement: placement, isOpen: bottomTabs.isToolWindowOpen(tab),
            toggle: { [weak self] in self?.bottomTabs.toggleToolWindow(tab) },
            order: order,
            // `focus:` keeps its label like the arguments above it.
            // swiftlint:disable:next trailing_closure
            focus: { [weak self] in self?.bottomTabs.showAndFocus(tab) }
        )
    }
}
