import AppKit
import SwiftUI

/// Sets a `FocusState` when a workspace focus request lands.
///
/// The request is identified by `requestID` so a second request still fires after the first was
/// consumed. `consume` returns whether this view should take the keyboard (and clears the pending
/// request); a remount from a mouse click, with nothing pending, leaves focus where it is. It is
/// asked once when the view appears (a shortcut that switched tabs made the request before the new
/// tab's view existed) and once per new `requestID`.
struct IDEFocusRequestTaker: ViewModifier {
    let requestID: UInt64
    let consume: () -> Bool
    let takeFocus: () -> Void

    init(requestID: UInt64, consume: @escaping () -> Bool, takeFocus: @escaping () -> Void) {
        self.requestID = requestID
        self.consume = consume
        self.takeFocus = takeFocus
    }

    init(requestID: UInt64, consume: @escaping () -> Bool, focus: FocusState<Bool>.Binding) {
        self.init(requestID: requestID, consume: consume, takeFocus: { focus.wrappedValue = true })
    }

    func body(content: Content) -> some View {
        content
            .onAppear { takeFocusIfRequested() }
            .onChange(of: requestID) { _, _ in takeFocusIfRequested() }
    }

    private func takeFocusIfRequested() {
        guard consume() else { return }
        takeFocus()
    }
}

/// Moves the keyboard onto a `.focusable()` view when a workspace focus request lands, using a
/// focus state of its own.
struct IDEFocusOnRequest: ViewModifier {
    let requestID: UInt64
    let consume: () -> Bool
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .modifier(IDEFocusRequestTaker(requestID: requestID, consume: consume, focus: $isFocused))
    }
}

/// A sidebar tab's view that takes the keyboard when its tool-window shortcut shows the tab. A
/// click on the tab bar makes no request, so typing in the editor is not interrupted.
private struct IDESidebarFocus: ViewModifier {
    @Environment(IDEWorkspace.self) private var workspace
    let tab: IDESidebarTab
    var focus: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        content.modifier(IDEFocusRequestTaker(
            requestID: workspace.sidebar.sidebarFocusRequestID,
            consume: { workspace.sidebar.consumeSidebarFocusIfNeeded(for: tab) },
            focus: focus
        ))
    }
}

/// The same for the project sidebar (Gradle, Maven, SwiftPM, npm, Xcode), which has one slot.
private struct IDEProjectSidebarFocus: ViewModifier {
    @Environment(IDEWorkspace.self) private var workspace
    let takeFocus: () -> Void

    func body(content: Content) -> some View {
        content.modifier(IDEFocusRequestTaker(
            requestID: workspace.sidebar.projectSidebarFocusRequestID,
            consume: { workspace.sidebar.consumeProjectSidebarFocusIfNeeded() },
            takeFocus: takeFocus
        ))
    }
}

/// The bottom tab a view sits in, and the panel's latest focus request. `IDETerminalPanel` sets it
/// around each tab's content, so a tab's list or console answers only a request meant for that tab.
struct IDEBottomTabFocusRequest: Equatable {
    let tab: IDEBottomPanelTab
    let id: UInt64
    let panel: IDEBottomPanelModel

    /// True once per request, for the first view of the tab that asks.
    @MainActor
    func take() -> Bool {
        panel.consumeFocusRequest(for: tab)
    }

    /// For an AppKit view, from `makeNSView` and `updateNSView`: makes `view` first responder when the
    /// tab was asked for. Waits a turn, since a new view is not in its window yet.
    @MainActor
    func focusIfRequested(_ view: NSView) {
        guard take() else {
            return
        }
        Task { @MainActor [weak view] in
            guard let view else {
                return
            }
            view.window?.makeFirstResponder(view)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tab == rhs.tab && lhs.id == rhs.id && lhs.panel === rhs.panel
    }
}

extension EnvironmentValues {
    @Entry var ideBottomTabFocus: IDEBottomTabFocusRequest?
}

/// A bottom tab's view that takes the keyboard when the tab's shortcut, menu command or Go to Tool
/// Window shows it.
private struct IDEBottomTabFocus: ViewModifier {
    @Environment(\.ideBottomTabFocus) private var request
    let takeFocus: () -> Void

    func body(content: Content) -> some View {
        content.modifier(IDEFocusRequestTaker(
            requestID: request?.id ?? 0,
            consume: { request?.take() ?? false },
            takeFocus: takeFocus
        ))
    }
}

/// The same with a focus state of its own, for a table or list that has none.
private struct IDEBottomTabOwnFocus: ViewModifier {
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .modifier(IDEBottomTabFocus { isFocused = true })
    }
}

extension View {
    /// Sets `focus` when the user asked for the bottom tab this view is in.
    func ideBottomTabFocus(on focus: FocusState<Bool>.Binding) -> some View {
        modifier(IDEBottomTabFocus { focus.wrappedValue = true })
    }

    /// Runs `takeFocus` when the user asked for the bottom tab this view is in, for a view that keeps
    /// more than one field of focus.
    func ideBottomTabFocus(perform takeFocus: @escaping () -> Void) -> some View {
        modifier(IDEBottomTabFocus(takeFocus: takeFocus))
    }

    /// Focuses this table or list when the user asked for the bottom tab it is in.
    func ideBottomTabFocus() -> some View {
        modifier(IDEBottomTabOwnFocus())
    }

    func ideFocus(onRequest requestID: UInt64, consume: @escaping () -> Bool) -> some View {
        modifier(IDEFocusOnRequest(requestID: requestID, consume: consume))
    }

    /// Sets `focus` when the shortcut for sidebar `tab` shows it. Needs `IDEWorkspace` in the environment.
    func ideSidebarFocus(_ tab: IDESidebarTab, on focus: FocusState<Bool>.Binding) -> some View {
        modifier(IDESidebarFocus(tab: tab, focus: focus))
    }

    /// Sets `focus` when the project sidebar's shortcut shows it. Needs `IDEWorkspace` in the environment.
    func ideProjectSidebarFocus(on focus: FocusState<Bool>.Binding) -> some View {
        modifier(IDEProjectSidebarFocus(takeFocus: { focus.wrappedValue = true }))
    }

    /// Runs `takeFocus` when the project sidebar's shortcut shows it, for a panel that decides
    /// which of several fields should have the keyboard.
    func ideProjectSidebarFocus(perform takeFocus: @escaping () -> Void) -> some View {
        modifier(IDEProjectSidebarFocus(takeFocus: takeFocus))
    }
}
