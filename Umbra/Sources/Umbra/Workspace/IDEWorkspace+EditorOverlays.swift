import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra

/// Window glue for the editor overlays (semantic colours, gutter markers, the name index): what to
/// schedule for which pane, and what a marker click does. The scheduling itself is
/// `IDEEditorOverlayController`.
extension IDEWorkspace {
    func semanticHighlightingPreferenceChanged() {
        for pane in workbench.panes {
            let languageIdentifier = pane.selectedDocument?.intelligenceLanguageIdentifier
            scheduleSemanticHighlighting(host: host(for: pane.id), languageIdentifier: languageIdentifier, delay: .zero)
        }
    }

    /// Recolours a pane's file once typing pauses, for a language with a semantic token provider.
    /// `delay` debounces typing; opening a file or switching to one passes 0 so the semantic colours
    /// land with the first frames instead of repainting the tree-sitter ones later.
    func scheduleSemanticHighlighting(host: IDEEditorPaneHost, languageIdentifier: String?, delay: Duration? = nil) {
        let provider = preferences.semanticHighlighting ? languages.semanticTokens(for: languageIdentifier) : nil
        overlays.scheduleSemanticHighlighting(
            for: host.textView, provider: provider, delay: delay ?? settleDelay)
    }

    /// Recomputes every pane's markers: after a preference change, or when the index changed so
    /// other files' subtypes and overrides may have too.
    func javaGutterIconsPreferenceChanged() {
        for pane in workbench.panes {
            scheduleLineMarkers(host: host(for: pane.id), languageIdentifier: pane.selectedDocument?.intelligenceLanguageIdentifier, delay: .zero)
        }
    }

    /// Refreshes a pane's gutter icons once typing pauses, for a language with a line marker provider.
    /// How long typing must stay quiet before the window's settle work runs. One delay for every
    /// consumer; opening a file and changing a preference pass `.zero` instead.
    var settleDelay: Duration {
        .milliseconds(preferences.autoreparseDelayMilliseconds)
    }

    func scheduleLineMarkers(host: IDEEditorPaneHost, languageIdentifier: String?, delay: Duration? = nil) {
        overlays.scheduleLineMarkers(
            for: host.textView,
            provider: languages.lineMarkers(for: languageIdentifier),
            kinds: preferences.enabledJavaGutterIcons,
            disabledDescriptors: preferences.disabledMarkerDescriptorIDs,
            languageIdentifier: languageIdentifier,
            delay: delay ?? settleDelay
        ) { [weak self, weak host] stack in
            guard let self, let host else {
                return
            }
            self.lineMarkerStackClicked(stack, host: host)
        }
    }

    /// A click on the gutter icon of a line. A lone built-in marker keeps its own behaviour (↑ goes to the super method…). An
    /// extension marker, or several markers sharing the line, open a menu of what each offers, so nothing is hidden behind the
    /// visible icon; a lone extension marker with one action simply performs it.
    func lineMarkerStackClicked(_ stack: LineMarkerStack, host: IDEEditorPaneHost) {
    // swiftlint:disable:previous cyclomatic_complexity function_body_length
        if !stack.isStacked, stack.visible.descriptor == nil {
            lineMarkerClicked(stack.visible, host: host)
            return
        }
        let languageID = workbench.activePane.selectedDocument?.intelligenceLanguageIdentifier
        guard let provider = languages.lineMarkers(for: languageID) else {
            return
        }
        let textView = host.textView
        let source = textView.text
        let url = textView.documentURL
        Task { [weak self, weak host] in
            var sections: [(marker: LineMarker, items: [LineMarkerMenuItem])] = []
            for marker in stack.markers {
                var items: [LineMarkerMenuItem]
                if marker.descriptor != nil {
                    items = await provider.menu(for: marker, source: source, fileURL: url, documentID: DocumentID())
                } else {
                    items = Self.builtInMenuItems(for: marker)
                    if marker.kind == .siblingInherited {
                        let locations = await provider.siblingTargets(of: marker, source: source, fileURL: url, documentID: DocumentID())
                        let siblingItem = LineMarkerMenuItem(title: "Go to implemented interface methods",
                                                             symbolName: "arrow.up", action: .open(locations))
                        items = locations.isEmpty ? [] : [siblingItem]
                    }
                }
                if !items.isEmpty { sections.append((marker, items)) }
            }
            guard let self, let host, !sections.isEmpty else {
                return
            }
            if sections.count == 1, sections[0].items.count == 1 {
                self.performMarkerAction(sections[0].items[0].action, marker: sections[0].marker, host: host)
                return
            }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, section) in sections.enumerated() {
                if sections.count > 1 {
                    if index > 0 { menu.addItem(.separator()) }
                    menu.addItem(NSMenuItem.sectionHeader(title: section.marker.descriptor?.title ?? section.marker.tooltip))
                }
                for item in section.items {
                    let menuItem = IDEClosureMenuItem(title: item.title) { [weak self, weak host] in
                        guard let self, let host else {
                            return
                        }
                        self.performMarkerAction(item.action, marker: section.marker, host: host)
                    }
                    if let symbol = item.symbolName { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
                    menu.addItem(menuItem)
                }
            }
            IDERunGutterMenu.popUp(menu, in: host.textView)
        }
    }

    private static func builtInMenuItems(for marker: LineMarker) -> [LineMarkerMenuItem] {
        switch marker.kind {
        case .implementing, .overriding:
            return [LineMarkerMenuItem(title: "Go to super method", symbolName: "arrow.up", action: .navigate(.superMethod))]
        case .implemented, .overridden:
            return [LineMarkerMenuItem(title: "Go to implementations", symbolName: "arrow.down", action: .navigate(.implementation))]
        case .siblingInherited, .recursiveCall, .extended:
            return []
        }
    }

    func performMarkerAction(_ action: LineMarkerAction, marker: LineMarker, host: IDEEditorPaneHost) {
        switch action {
        case .navigate(let kind):
            host.intelligenceController?.navigate(kind: kind, atUTF16Offset: marker.anchorUTF16Offset)
        case .open(let locations):
            if locations.count == 1 {
                _ = openNavigationLocation(locations[0])
            } else if !locations.isEmpty {
                presentNavigationChoices(locations, kind: .definition)
            }
        case .command(let command):
            spring.performMarkerCommand(command)
        }
    }

    /// ↑ goes to the super method, ↓ lists the implementations, and a sibling marker lists the
    /// interface methods it implements.
    func lineMarkerClicked(_ lineMarker: LineMarker, host: IDEEditorPaneHost) {
        let textView = host.textView
        switch lineMarker.kind {
        case .implementing, .overriding:
            host.intelligenceController?.navigate(kind: .superMethod, atUTF16Offset: lineMarker.anchorUTF16Offset)
        case .implemented, .overridden:
            host.intelligenceController?.navigate(kind: .implementation, atUTF16Offset: lineMarker.anchorUTF16Offset)
        case .siblingInherited:
            guard let provider = languages.lineMarkers(for: workbench.activePane.selectedDocument?.intelligenceLanguageIdentifier) else {
                return
            }
            let source = textView.text
            let url = textView.documentURL
            Task { [weak self] in
                let locations = await provider.siblingTargets(of: lineMarker, source: source, fileURL: url, documentID: DocumentID())
                guard let self else {
                    return
                }
                if locations.count == 1 {
                    _ = self.openNavigationLocation(locations[0])
                } else if !locations.isEmpty {
                    self.presentNavigationChoices(locations, kind: .superMethod)
                }
            }
        case .recursiveCall, .extended:
            break
        }
    }

    func scheduleSemanticHighlighting(forEditedTextView textView: TextView) {
        for pane in workbench.panes {
            let paneHost = host(for: pane.id)
            if paneHost.textView === textView {
                scheduleSemanticHighlighting(host: paneHost, languageIdentifier: pane.selectedDocument?.intelligenceLanguageIdentifier)
                scheduleLineMarkers(host: paneHost, languageIdentifier: pane.selectedDocument?.intelligenceLanguageIdentifier)
            }
        }
    }
}
