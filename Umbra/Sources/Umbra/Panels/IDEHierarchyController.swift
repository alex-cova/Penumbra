import AppKit
import EditorIntelligence
import Penumbra

/// What the hierarchy tabs ask of the window: the active editor, the providers, navigation and the
/// bottom panel.
@MainActor
protocol IDEHierarchyHost: IDEEditorAccess {
    /// The language of the active document, which picks the provider.
    var activeLanguageIdentifier: String? { get }
    var languages: LanguageServiceRegistry { get }
    @discardableResult
    func openNavigationLocation(_ location: Location) -> Bool
    func showBottomTab(_ tab: IDEBottomPanelTab)
    /// Shows `tab` with the keyboard in it.
    func showAndFocusBottomTab(_ tab: IDEBottomPanelTab)
    func deselectBottomTab(_ tab: IDEBottomPanelTab)
    func isBottomTabAvailable(_ tab: IDEBottomPanelTab) -> Bool
}

/// Type and call hierarchy: the live tabs, their pinned snapshots, and jumping from a node to its file.
@MainActor @Observable
final class IDEHierarchyController {
    weak var host: (any IDEHierarchyHost)?

    /// The Type Hierarchy tab's content; empty until ⌃H (or Java > Type Hierarchy) asks for one.
    let typeHierarchy = IDETypeHierarchyStore()
    /// Hierarchies kept with Pin Tab, and which one the tab shows (nil: the live one).
    let typePins = IDEHierarchyPinSet<IDETypeHierarchyStore>()
    let callHierarchy = IDECallHierarchyStore()
    let callPins = IDEHierarchyPinSet<IDECallHierarchyStore>()

    /// What the Type Hierarchy tab shows: the pinned hierarchy that is selected, else the live one.
    var visibleTypeHierarchy: IDETypeHierarchyStore { typePins.visible(live: typeHierarchy) }
    var visibleCallHierarchy: IDECallHierarchyStore { callPins.visible(live: callHierarchy) }

    func attach(host: any IDEHierarchyHost) {
        self.host = host
    }

    // MARK: - Type hierarchy

    /// Shows the hierarchy of the type at the active editor's caret (⌃H). Always handles the
    /// request: outside a Java type the tab says so instead of the key doing nothing.
    @discardableResult
    func showTypeHierarchy() -> Bool {
        showHierarchy(kind: .type)
    }

    /// Shows the hierarchy of the method at the active editor's caret (⇧⌘H): the classes that
    /// declare it and the ones below them, each marked by what it does with it.
    @discardableResult
    func showMethodHierarchy() -> Bool {
        showHierarchy(kind: .method)
    }

    private func showHierarchy(kind: IDETypeHierarchyStore.Kind) -> Bool {
        let textView = host?.activeEditor?.textView
        let url = textView?.documentURL
        let languageIdentifier = host?.activeLanguageIdentifier
        // A new request goes to the live view, whichever pinned one was showing.
        typePins.selectedID = nil
        // Each store keeps its own provider lookup, so a pinned copy still expands after the live
        // view has moved on to another kind or language.
        typeHierarchy.loader = { [weak self] node, direction, scope, file in
            guard let provider = self?.typeHierarchyProvider(kind: kind, language: languageIdentifier) else { return [] }
            switch direction {
            case .supertypes: return await provider.supertypes(of: node, file: file)
            case .subtypes: return await provider.subtypes(of: node, file: file, scope: scope)
            }
        }
        guard let provider = typeHierarchyProvider(kind: kind, language: languageIdentifier) else {
            typeHierarchy.show(message: "\(kind.title) is not available for \(IDELanguageSupport.displayName(forIdentifier: languageIdentifier)) files")
            host?.showBottomTab(.typeHierarchy)
            return true
        }
        guard let textView else { return true }
        let source = textView.text
        let offset = textView.selectedRange.location
        Task { [weak self, weak textView] in
            let root = await provider.rootItem(source: source, fileURL: url, utf16Offset: offset)
            guard let self else { return }
            if let root {
                self.typeHierarchy.show(root: root, file: url, kind: kind, languageIdentifier: languageIdentifier)
            } else {
                self.typeHierarchy.show(message: kind == .method ? "No method at the caret" : "No type at the caret")
            }
            self.reveal(.typeHierarchy, movesKeyboard: textView?.selectedRange.location == offset)
        }
        return true
    }

    /// The tree takes the keyboard unless the user went on in the editor while it was being resolved.
    private func reveal(_ tab: IDEBottomPanelTab, movesKeyboard: Bool) {
        if movesKeyboard {
            host?.showAndFocusBottomTab(tab)
        } else {
            host?.showBottomTab(tab)
        }
    }

    private func typeHierarchyProvider(kind: IDETypeHierarchyStore.Kind, language: String?) -> (any TypeHierarchyProviding)? {
        kind == .method ? host?.languages.methodHierarchy(for: language) : host?.languages.typeHierarchy(for: language)
    }

    /// Closes what the Type Hierarchy tab shows: a pinned hierarchy goes, the live one is cleared.
    /// The tab itself goes when nothing is left.
    func closeTypeHierarchy() {
        if let pin = typePins.selectedID {
            unpinTypeHierarchy(pin)
        } else {
            typeHierarchy.clear()
        }
        deselectIfUnavailable(.typeHierarchy)
    }

    /// Pin Tab: keeps the hierarchy on screen as a copy, so the next one opens in the live view.
    func pinTypeHierarchy() {
        let store = visibleTypeHierarchy
        guard let root = store.root else { return }
        typePins.pin(title: "\(store.kind.title): \(root.name)", store: store.copy())
    }

    func unpinTypeHierarchy(_ id: UUID) {
        typePins.unpin(id)
        deselectIfUnavailable(.typeHierarchy)
    }

    /// Opens the declaration of a hierarchy node: in the project, or in an attached source. A type
    /// with no source (a class file) has nowhere to go, so the system beeps.
    func openTypeHierarchyNode(_ node: HierarchyItem, in store: IDETypeHierarchyStore) {
        guard let provider = typeHierarchyProvider(kind: store.kind, language: store.languageIdentifier) else { return }
        let file = store.file
        Task { [weak self] in
            guard let location = await provider.location(of: node, file: file), let url = location.url else {
                NSSound.beep()
                return
            }
            _ = self?.host?.openNavigationLocation(Location(
                documentID: DocumentID(), url: url, range: location.range, displayName: node.name
            ))
        }
    }

    // MARK: - Call hierarchy

    @discardableResult
    func showCallHierarchy() -> Bool {
        let textView = host?.activeEditor?.textView
        let url = textView?.documentURL
        let languageIdentifier = host?.activeLanguageIdentifier
        callPins.selectedID = nil
        callHierarchy.loader = { [weak self] node, direction, scope, file in
            guard let provider = self?.host?.languages.callHierarchy(for: languageIdentifier) else { return [] }
            switch direction {
            case .callers: return await provider.callers(of: node, file: file, scope: scope)
            case .callees: return await provider.callees(of: node, file: file)
            }
        }
        guard let provider = host?.languages.callHierarchy(for: languageIdentifier) else {
            callHierarchy.show(message: "Call Hierarchy is not available for \(IDELanguageSupport.displayName(forIdentifier: languageIdentifier)) files")
            host?.showBottomTab(.callHierarchy)
            return true
        }
        guard let textView else { return true }
        let source = textView.text
        let offset = textView.selectedRange.location
        Task { [weak self, weak textView] in
            let root = await provider.rootItem(source: source, fileURL: url, utf16Offset: offset)
            guard let self else { return }
            if let root {
                self.callHierarchy.show(root: root, file: url, languageIdentifier: languageIdentifier)
            } else {
                self.callHierarchy.show(message: "No method or field at the caret")
            }
            self.reveal(.callHierarchy, movesKeyboard: textView?.selectedRange.location == offset)
        }
        return true
    }

    func closeCallHierarchy() {
        if let pin = callPins.selectedID {
            unpinCallHierarchy(pin)
        } else {
            callHierarchy.clear()
        }
        deselectIfUnavailable(.callHierarchy)
    }

    func pinCallHierarchy() {
        let store = visibleCallHierarchy
        guard let root = store.root else { return }
        callPins.pin(title: "Call Hierarchy: \(root.name)", store: store.copy())
    }

    func unpinCallHierarchy(_ id: UUID) {
        callPins.unpin(id)
        deselectIfUnavailable(.callHierarchy)
    }

    func openCallHierarchyNode(_ node: HierarchyItem, in store: IDECallHierarchyStore) {
        guard let provider = host?.languages.callHierarchy(for: store.languageIdentifier) else { return }
        let file = store.file
        Task { [weak self] in
            guard let location = await provider.location(of: node, file: file), let url = location.url else {
                NSSound.beep()
                return
            }
            _ = self?.host?.openNavigationLocation(Location(
                documentID: DocumentID(), url: url, range: location.range, displayName: node.name
            ))
        }
    }

    // MARK: - Teardown

    /// Drops every hierarchy, live and pinned, and the tabs with them. Close Folder uses it: a
    /// hierarchy describes the project that was closed.
    func closeAllHierarchies() {
        typeHierarchy.clear()
        callHierarchy.clear()
        typePins.removeAll()
        callPins.removeAll()
        host?.deselectBottomTab(.typeHierarchy)
        host?.deselectBottomTab(.callHierarchy)
    }

    private func deselectIfUnavailable(_ tab: IDEBottomPanelTab) {
        if host?.isBottomTabAvailable(tab) == false { host?.deselectBottomTab(tab) }
    }
}
