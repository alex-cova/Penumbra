import AppKit
import Foundation
import Observation
import Penumbra

/// What the palette controller asks of its window.
@MainActor
protocol IDEPaletteHost: IDEProjectRoot, IDEEditorAccess {
    /// Fills a new palette's providers, actions and command registry. That is window glue: the
    /// lists read every feature of the window.
    func configurePalette(_ palette: CommandPaletteController)
    /// The active tab is a hex editor, which has its own Go to Offset.
    var activeDocumentIsBinary: Bool { get }
    func showHexGoToOffset()
    func notifyNoToolWindows()
    /// The Structure tab, for a file the palette has no declarations for.
    func showStructureSidebar()
}

/// The window's one Spotlight-style palette (`CommandPaletteController` in Penumbra): creating it
/// against the first editor, pointing it at whichever pane is active, installing its overlay and
/// presenting each of its lists. Owned by `IDEWorkspace` as `palette`; what goes into the palette is
/// `IDEWorkspace.configurePalette` (`IDEWorkspace+Palette.swift`).
@MainActor
@Observable
final class IDEPaletteController {
    /// The palette, once the first editor exists. Nothing in the window observes it.
    @ObservationIgnored private(set) var current: CommandPaletteController?
    @ObservationIgnored private weak var overlayContainer: NSView?
    @ObservationIgnored private weak var host: (any IDEPaletteHost)?

    func attach(host: any IDEPaletteHost) {
        self.host = host
    }

    /// Installs the overlay on a window-level host view. Clicks pass through that view while the
    /// palette is hidden.
    func attachOverlay(to container: NSView) {
        overlayContainer = container
        current?.installOverlay(in: container)
    }

    /// One palette for the window: created against the first pane, then retargeted as panes
    /// activate so go-to-line, in-buffer search and Find Action run on the focused editor.
    @discardableResult
    func shared(for textView: TextView) -> CommandPaletteController {
        if let existing = current {
            retarget(to: textView)
            existing.bindActions(to: textView)
            return existing
        }
        let palette = CommandPaletteController(
            textView: textView,
            overlayContainer: overlayContainer,
            bindActions: true
        )
        host?.configurePalette(palette)
        palette.applyPaletteChromeTheme(IDEAppearance.paletteChromeTheme)
        current = palette
        return palette
    }

    /// A pane became active: the palette acts on its editor and searches the open folder.
    func retarget(to textView: TextView) {
        current?.attach(to: textView)
        current?.workspaceRoot = host?.projectRootURL
    }

    func projectRootChanged(_ url: URL?) {
        current?.workspaceRoot = url
    }

    func applyChromeTheme(_ theme: PaletteChromeTheme) {
        current?.applyPaletteChromeTheme(theme)
    }

    // MARK: Lists

    func showCommandPalette() {
        activePalette()?.presentFindAction()
    }

    func showQuickOpen() {
        activePalette()?.presentQuickOpen()
    }

    func showRecentLocations() {
        _ = activePalette()?.presentRecentLocations()
    }

    /// Lists the tool windows (Terminal, Problems, …) and opens the one chosen.
    func showToolWindows() {
        guard let palette = activePalette() else { return }
        if !palette.presentToolWindows() {
            host?.notifyNoToolWindows()
        }
    }

    /// Lists the declarations of the focused file (⌘F12 in the IntelliJ keymap).
    func showFileStructure() {
        guard let palette = activePalette() else { return }
        if !palette.presentFileSymbols() {
            // Fall back to the sidebar Structure tab rather than silently doing nothing.
            host?.showStructureSidebar()
        }
    }

    func showGoToSymbol() {
        activePalette()?.presentSymbols()
    }

    func showGoToPackage() {
        activePalette()?.presentPackages()
    }

    func showGoToLine() {
        if host?.activeDocumentIsBinary == true {
            host?.showHexGoToOffset()
            return
        }
        activePalette()?.presentGoToLine()
    }

    /// The shared palette, pointed at the active pane's editor.
    private func activePalette() -> CommandPaletteController? {
        guard let textView = host?.activeEditor?.textView else { return nil }
        return shared(for: textView)
    }
}
