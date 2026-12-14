import AppKit
import ObjectiveC
import os
import Penumbra

/// Connects Vim mode to one `TextView`: turns its key events into `IDEVimKey`s for the engine,
/// sets the caret shape for the mode, runs the editor features Vim commands ask for and reports
/// the mode to the status bar.
///
/// `IDEPreferences.apply(to:)` attaches one to every text view it configures (documents,
/// multibuffers, diffs) and turns it on or off with the Vim Mode setting, so the setting takes
/// effect live. Vim takes the text view's `keyDownHandler`, which runs before the key-down
/// interceptors (completion, multibuffer): in insert mode it lets every key but Escape and a few
/// Control chords through to them.
@MainActor
final class IDEVimController {
    /// Registers are shared by every editor, as in Vim: yank in one file, put in another.
    static let sharedRegisters: IDEVimRegisters = {
        let registers = IDEVimRegisters()
        registers.clipboard = IDEVimPasteboardClipboard()
        return registers
    }()

    /// Global marks (`mA`) and mappings (`:nmap`, the vimrc) are shared by every editor too.
    static let sharedFileMarks = IDEVimFileMarks()
    static let sharedConfiguration = IDEVimConfiguration()

    private nonisolated(unsafe) static var controllerKey = 0

    /// The controller attached to `textView`, created (turned off) the first time.
    static func attach(to textView: TextView) -> IDEVimController {
        if let existing = objc_getAssociatedObject(textView, &controllerKey) as? IDEVimController {
            return existing
        }
        let controller = IDEVimController(textView: textView)
        objc_setAssociatedObject(textView, &controllerKey, controller, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        attached.add(controller)
        return controller
    }

    /// Every attached controller, weakly: each lives as long as its text view.
    private static let attached = NSHashTable<IDEVimController>.weakObjects()

    /// The Vim Mode setting changed: turn it on or off in every editor that has a controller,
    /// including multibuffers and diffs that the workspace's preference pass does not reach.
    static func setEnabledEverywhere(_ enabled: Bool) {
        for controller in attached.allObjects {
            controller.setEnabled(enabled)
        }
    }

    // MARK: - vimrc

    private static var vimrcLoaded = false
    private static let log = Logger(subsystem: "com.umbra.editor", category: "vim")

    /// Reads `~/.umbravimrc` (or `~/.config/umbra/vimrc`) the first time Vim mode is on.
    static func loadVimrcIfNeeded() {
        guard !vimrcLoaded else { return }
        vimrcLoaded = true
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = IDEVimConfiguration.vimrcCandidates(home: home)
        Task {
            let found = await Task.detached(priority: .utility) { () -> (path: String, text: String)? in
                for path in candidates {
                    if let text = try? String(contentsOfFile: path, encoding: .utf8) {
                        return (path, text)
                    }
                }
                return nil
            }.value
            guard let found else { return }
            Self.sharedConfiguration.reset()
            let problems = Self.sharedConfiguration.source(found.text)
            if !problems.isEmpty {
                Self.log.notice("vimrc \(found.path, privacy: .public): \(problems.joined(separator: "; "), privacy: .public)")
            }
        }
    }

    /// `:source file`: runs the file's mappings and settings in every editor.
    private func source(_ path: String) -> Bool {
        Task {
            let text = await Task.detached(priority: .userInitiated) {
                try? String(contentsOfFile: path, encoding: .utf8)
            }.value
            guard let text else {
                engine.setMessage("Can't open file \(path)")
                publishStatus()
                return
            }
            let problems = Self.sharedConfiguration.source(text)
            engine.setMessage(problems.first.map { "Error in \((path as NSString).lastPathComponent) \($0)" })
            publishStatus()
        }
        return true
    }

    /// The controller attached to `textView`, if any.
    static func controller(for textView: TextView) -> IDEVimController? {
        objc_getAssociatedObject(textView, &controllerKey) as? IDEVimController
    }

    private unowned let textView: TextView
    let engine: IDEVimEngine
    /// The caret shape outside Vim's normal and visual modes (the user's Caret Shape setting).
    var insertCaretShape: CaretShape = .bar {
        didSet { applyCaretShape() }
    }
    /// Closes the completion popup if it is showing; returns whether it was. The workspace sets
    /// it for document editors, so Escape in insert mode closes the popup before leaving insert.
    var dismissPopup: (() -> Bool)?
    /// Whether the completion popup shows, for `pumvisible()` in `<expr>` mappings.
    var isPopupVisible: (() -> Bool)?

    private(set) var isEnabled = false

    /// The document the editor shows (its id and file), for marks and `:e`. The workspace sets
    /// it for document editors.
    var document: (() -> (id: UUID, path: String?)?)? {
        get { buffer.document }
        set { buffer.document = newValue }
    }
    private let buffer: IDEVimTextViewBuffer

    private init(textView: TextView) {
        self.textView = textView
        buffer = IDEVimTextViewBuffer(textView: textView)
        engine = IDEVimEngine(
            buffer: buffer,
            registers: Self.sharedRegisters,
            fileMarks: Self.sharedFileMarks,
            configuration: Self.sharedConfiguration
        )
        engine.onModeChange = { [weak self] _ in
            self?.applyCaretShape()
        }
        engine.onStatusChange = { [weak self] in
            self?.publishStatus()
        }
        engine.performHostAction = { [weak self] action in
            self?.perform(action) ?? false
        }
        engine.hostQuery = { [weak self] query in
            self?.answer(query)
        }
        // A key that may start a longer mapping waits `timeoutlen` for the rest.
        engine.onMapTimeoutRequest = { [weak self] duration, generation in
            Task { [weak self] in
                try? await Task.sleep(for: duration)
                guard let self, self.isEnabled else { return }
                self.engine.mapTimeoutElapsed(generation: generation)
            }
        }
        // The status bar is per window: show this editor's mode when it takes focus.
        textView.addFocusObserver { [weak self] focused in
            if focused { self?.publishStatus() }
        }
        let previous = textView.keyDownHandler
        textView.keyDownHandler = { [weak self] event in
            if let self, self.isEnabled, self.handle(event) {
                return true
            }
            return previous?(event) ?? false
        }
    }

    /// Turns Vim mode on or off for this editor. Turning it on starts in normal mode.
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            Self.loadVimrcIfNeeded()
            engine.reset()
            publishStatus()
        } else {
            engine.reset()
            IDEVimStatus.shared.clear(window: textView.window)
        }
        applyCaretShape()
    }

    // MARK: - Keys

    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        // A chord (⌘, ⌥, a function key, Shift with Tab or an arrow) goes to Vim only when a
        // mapping uses it; otherwise the menus and the editor keep it, or Vim sees the plain key.
        let plain = Self.key(for: event)
        let chord = Self.chordKey(for: event)
        let key: IDEVimKey
        if let chord, chord != plain, engine.mapsChord(chord) {
            key = chord
        } else if let plain {
            key = plain
        } else {
            return false
        }
        // Escape in insert mode closes the completion popup first and stays in insert mode; the
        // next Escape leaves it.
        if key.isEscape, engine.mode == .insert || engine.mode == .replace,
           engine.commandLine == nil, dismissPopup?() == true {
            return true
        }
        let before = textView.selectedRanges
        let handled = engine.handle(key)
        if handled {
            revealCaret(ifChangedFrom: before)
        }
        return handled
    }

    /// Keeps the caret on screen after a motion. The engine moves selections without scrolling.
    private func revealCaret(ifChangedFrom before: [NSRange]) {
        let after = textView.selectedRanges
        guard after != before else { return }
        let head: Int
        if engine.mode.isVisual {
            head = engine.visualHead
        } else {
            head = after.first?.location ?? 0
        }
        textView.scrollRangeToVisible(NSRange(location: min(head, textView.documentLength), length: 0))
    }

    /// The key Vim sees for `event`, or `nil` for keys it always leaves to the app and the editor:
    /// ⌘ and ⌥ shortcuts, function keys, and arrows with modifiers (selection, carets).
    static func key(for event: NSEvent) -> IDEVimKey? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.option) {
            return nil
        }
        let control = flags.contains(.control)
        let shift = flags.contains(.shift)
        if let special = special(forKeyCode: event.keyCode) {
            switch special {
            case .left, .right, .up, .down, .home, .end, .pageUp, .pageDown:
                if control || shift { return nil }
            case .escape:
                break
            case .enter, .backspace, .delete, .tab:
                if control { return nil }
            default:
                return nil
            }
            return .special(special)
        }
        if control {
            guard let characters = event.charactersIgnoringModifiers?.lowercased(),
                  characters.count == 1, let character = characters.first else { return nil }
            return .ctrl(character)
        }
        // Function keys and other non-text keys arrive as private-use characters.
        guard let characters = event.characters, characters.count == 1, let character = characters.first,
              !character.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }),
              !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return nil
        }
        return .char(character)
    }

    /// The key with every modifier it was pressed with, for mappings like `<D-s>`, `<M-j>`,
    /// `<F5>` and `<S-Tab>`; nil for keys that have no name in Vim.
    static func chordKey(for event: NSEvent) -> IDEVimKey? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let control = flags.contains(.control)
        let command = flags.contains(.command)
        let option = flags.contains(.option)
        let shift = flags.contains(.shift)
        if let special = special(forKeyCode: event.keyCode) ?? functionKey(forKeyCode: event.keyCode) {
            return IDEVimKey(text: "", special: special, control: control, command: command, option: option, shift: shift)
        }
        // The key without ⌥ (which types other characters) but with Shift.
        guard var characters = event.charactersIgnoringModifiers, characters.count == 1,
              let character = characters.first,
              !character.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }),
              !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return nil
        }
        if control { characters = characters.lowercased() }
        return IDEVimKey(text: characters, control: control, command: command, option: option)
    }

    private static func functionKey(forKeyCode keyCode: UInt16) -> IDEVimKey.Special? {
        let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        guard let index = codes.firstIndex(of: keyCode) else { return nil }
        return IDEVimKey.Special.functionKeys[index]
    }

    private static func special(forKeyCode keyCode: UInt16) -> IDEVimKey.Special? {
        switch keyCode {
        case 53: return .escape
        case 36, 76: return .enter
        case 51: return .backspace
        case 117: return .delete
        case 48: return .tab
        case 123: return .left
        case 124: return .right
        case 125: return .down
        case 126: return .up
        case 115: return .home
        case 119: return .end
        case 116: return .pageUp
        case 121: return .pageDown
        default: return nil
        }
    }

    // MARK: - Mode display

    private func applyCaretShape() {
        guard isEnabled else {
            textView.caretShape = insertCaretShape
            return
        }
        switch engine.mode {
        case .normal, .visual:
            textView.caretShape = .block
        case .replace:
            textView.caretShape = .underline
        case .insert:
            textView.caretShape = insertCaretShape
        }
    }

    private func publishStatus() {
        guard isEnabled else { return }
        IDEVimStatus.shared.update(
            modeLabel: engine.mode.label,
            detail: engine.statusDetail,
            isCommandLine: engine.commandLine != nil,
            window: textView.window
        )
    }

    // MARK: - Editor features

    private var workspace: IDEWorkspace? {
        textView.window.flatMap { IDEWindowRegistry.shared.workspace(for: $0) }
    }

    private func perform(_ action: IDEVimHostAction) -> Bool {
        switch action {
        case .save:
            guard let workspace else { return false }
            Task { _ = await workspace.writeActiveDocument() }
            return true
        case .saveAll:
            guard let workspace else { return false }
            Task { _ = await workspace.saveAll() }
            return true
        case .close(let force):
            guard let workspace else { return false }
            // `:q!` drops unsaved changes, as in Vim; `:q` saves first, as Umbra's ⌘W does.
            if force {
                workspace.closeActiveTab()
            } else {
                workspace.requestCloseActiveTab()
            }
            return true
        case .saveAndClose:
            guard let workspace else { return false }
            Task {
                if await workspace.writeActiveDocument() {
                    workspace.requestCloseActiveTab()
                }
            }
            return true
        case .closeAll:
            guard let workspace else { return false }
            // Saves before closing even when forced: losing every file to one typo is too much.
            workspace.requestCloseAllTabs(in: workspace.workbench.activePaneID)
            return true
        case .goToDefinition, .goToDeclaration:
            return textView.perform(.goToDefinition)
        case .goToTypeDefinition:
            return textView.perform(.goToTypeDefinition)
        case .goToImplementation:
            return textView.perform(.goToImplementation)
        case .findUsages:
            return textView.perform(.findUsages)
        case .hover:
            return textView.perform(.quickDocumentation)
        case .codeActions:
            return textView.perform(.showContextActions)
        case .rename:
            return textView.perform(.rename)
        case .toggleComment:
            return textView.perform(.toggleComment)
        case .nextProblem:
            return textView.perform(.goToNextProblem)
        case .previousProblem:
            return textView.perform(.goToPreviousProblem)
        case .nextChange:
            return textView.perform(.nextChange)
        case .previousChange:
            return textView.perform(.previousChange)
        case .fold:
            return textView.perform(.collapseRegion)
        case .unfold:
            return textView.perform(.expandRegion)
        case .toggleFold:
            return textView.perform(.collapseRegion) || textView.perform(.expandRegion)
        case .foldAll:
            return textView.perform(.collapseAllRegions)
        case .unfoldAll:
            return textView.perform(.expandAllRegions)
        case .navigateBack:
            return textView.perform(.navigateBack)
        case .navigateForward:
            return textView.perform(.navigateForward)
        case .dismissPopups:
            textView.cancelSnippetSession()
            return dismissPopup?() ?? false
        case .openFile(let path, let row, let column, let split):
            guard let workspace else { return false }
            openFile(path, row: row, column: column, split: split, in: workspace)
            return true
        case .reloadFile(let force):
            guard let workspace else { return false }
            return reloadFile(force: force, in: workspace)
        case .newFile(let split):
            guard let workspace else { return false }
            workspace.openUntitled(displayName: "Untitled", text: "", inNewSplit: split.map(Self.edge(for:)))
            return true
        case .split(let split):
            guard let workspace else { return false }
            split == .right ? workspace.tabs.splitRight() : workspace.tabs.splitDown()
            return true
        case .selectTab(let target):
            guard let workspace else { return false }
            return selectTab(target, in: workspace)
        case .focusPane(let direction):
            guard let workspace else { return false }
            focusPane(direction, in: workspace)
            return true
        case .closePane:
            guard let workspace else { return false }
            let panes = workspace.workbench.layout.flattenedPanes()
            let active = workspace.workbench.activePaneID
            guard panes.count > 1, let index = panes.firstIndex(where: { $0.id == active }) else {
                engine.setMessage("Cannot close last window")
                return true
            }
            // Closing a pane drops its tabs: the unsaved ones move to the split that takes over,
            // as Vim keeps a hidden buffer.
            let next = panes[index > 0 ? index - 1 : index + 1].id
            let moved = keepUnsavedTabs(from: [active], to: next, in: workspace)
            if workspace.workbench.layout.findPane(id: active) != nil {
                workspace.tabs.closePane(active)
            }
            workspace.tabs.focusPane(next)
            if moved > 0 { engine.setMessage(Self.keptMessage(moved)) }
            return true
        case .onlyPane:
            guard let workspace else { return false }
            let active = workspace.workbench.activePaneID
            let others = workspace.workbench.layout.flattenedPanes().map(\.id).filter { $0 != active }
            let moved = keepUnsavedTabs(from: others, to: active, in: workspace)
            workspace.tabs.unsplit(from: active)
            if moved > 0 { engine.setMessage(Self.keptMessage(moved)) }
            return true
        case .sourceFile(let path):
            return source(path)
        }
    }

    // MARK: - Files, tabs and panes

    /// `:e file`, `:sp file`, `:vs file` and a jump to a file mark: opens the file (or goes to
    /// its tab), then puts the cursor on `row` and `column` when given.
    private func openFile(_ path: String, row: Int?, column: Int?, split: IDEVimSplit?, in workspace: IDEWorkspace) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
            engine.setMessage("\"\((path as NSString).lastPathComponent)\" is a directory")
            return
        }
        // A file that isn't there yet opens empty and is written there on the first save, as in
        // Vim. Asked for again before then, its tab comes back.
        guard FileManager.default.fileExists(atPath: url.path) else {
            if split == nil, let (paneID, document) = Self.unsavedDocument(proposedFor: url, in: workspace) {
                workspace.tabs.selectTab(document.id, in: paneID)
                return
            }
            let document = workspace.openUntitled(displayName: url.lastPathComponent, text: "",
                                                  inNewSplit: split.map(Self.edge(for:)))
            document?.proposedURL = url
            if let document {
                workspace.applyLanguageInferredFromURL(url, document: document, in: workspace.workbench.activePane)
            }
            engine.setMessage("\"\(url.lastPathComponent)\" [New]")
            return
        }
        Task {
            if let split {
                await workspace.openDocument(from: url, inNewSplit: Self.edge(for: split))
            } else {
                await workspace.openDocument(from: url)
            }
            guard let row else { return }
            let textView = workspace.host(for: workspace.workbench.activePaneID).textView
            guard let controller = Self.controller(for: textView) else { return }
            controller.engine.place(row: row, column: column)
            textView.scrollRangeToVisible(NSRange(location: textView.selectedRange.location, length: 0))
        }
    }

    private nonisolated static func edge(for split: IDEVimSplit) -> EditorSplitEdge {
        split == .right ? .trailing : .bottom
    }

    /// An open tab that `:e` made for a file that doesn't exist yet.
    private static func unsavedDocument(proposedFor url: URL, in workspace: IDEWorkspace) -> (UUID, WorkbenchDocument)? {
        for pane in workspace.workbench.layout.flattenedPanes() {
            if let document = pane.documents.first(where: { $0.url == nil && $0.proposedURL == url }) {
                return (pane.id, document)
            }
        }
        return nil
    }

    /// `:e` and `:e!` with no file: reload the file from disk. Without `!` a file with unsaved
    /// changes stays as it is, as in Vim.
    private func reloadFile(force: Bool, in workspace: IDEWorkspace) -> Bool {
        let pane = workspace.workbench.activePane
        guard let document = pane.selectedDocument, document.url != nil else {
            engine.setMessage("No file name")
            return true
        }
        guard document.isDirty else {
            workspace.reloadActiveFromDisk()
            return true
        }
        guard force, document.contentKind == .text else {
            engine.setMessage("No write since last change (add ! to override)")
            return true
        }
        let id = document.id
        let name = document.displayName
        Task {
            guard let document = workspace.workbench.allDocuments().first(where: { $0.id == id }) else { return }
            do {
                try await workspace.reloadDocumentFromDisk(document)
            } catch {
                engine.setMessage("Can't reload \(name)")
                publishStatus()
            }
        }
        return true
    }

    /// `gt`, `gT`, `:bn`, `:b 3`, `:b name`: a tab of the active pane.
    private func selectTab(_ target: IDEVimTabTarget, in workspace: IDEWorkspace) -> Bool {
        let pane = workspace.workbench.activePane
        let documents = pane.documents
        guard !documents.isEmpty else { return true }
        let chosen: WorkbenchDocument?
        switch target {
        case .next:
            workspace.tabs.selectAdjacentTab(forward: true)
            return true
        case .previous:
            workspace.tabs.selectAdjacentTab(forward: false)
            return true
        case .first:
            chosen = documents.first
        case .last:
            chosen = documents.last
        case .number(let number):
            guard documents.indices.contains(number - 1) else {
                engine.setMessage("Buffer \(number) does not exist")
                return true
            }
            chosen = documents[number - 1]
        case .named(let name):
            let matches = documents.filter { $0.displayName.localizedCaseInsensitiveContains(name) }
            let exact = matches.filter { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
            guard let found = exact.count == 1 ? exact.first : (matches.count == 1 ? matches.first : nil) else {
                engine.setMessage(matches.isEmpty ? "No matching buffer for \(name)" : "More than one match for \(name)")
                return true
            }
            chosen = found
        }
        if let chosen { workspace.tabs.selectTab(chosen.id, in: pane.id) }
        return true
    }

    /// `⌃W h/j/k/l`: the pane whose editor lies that way, nearest first; `⌃W w/W` go round.
    private func focusPane(_ direction: IDEVimPaneDirection, in workspace: IDEWorkspace) {
        switch direction {
        case .next:
            workspace.tabs.focusAdjacentPane(forward: true)
            return
        case .previous:
            workspace.tabs.focusAdjacentPane(forward: false)
            return
        case .left, .right, .up, .down:
            break
        }
        let activeID = workspace.workbench.activePaneID
        let frames: [(id: UUID, frame: CGRect)] = workspace.workbench.layout.flattenedPanes().compactMap { pane in
            let host = workspace.host(for: pane.id)
            guard host.window != nil else { return nil }
            return (pane.id, host.convert(host.bounds, to: nil))
        }
        guard let current = frames.first(where: { $0.id == activeID })?.frame else { return }
        if let target = Self.neighbour(of: current, among: frames.filter { $0.id != activeID }, toward: direction) {
            workspace.tabs.focusPane(target)
        }
    }

    /// The frame next to `current` toward `direction`, in window coordinates (y grows up): the
    /// nearest one on that side that lines up with it, else the nearest on that side.
    static func neighbour(of current: CGRect, among frames: [(id: UUID, frame: CGRect)], toward direction: IDEVimPaneDirection) -> UUID? {
        let slack: CGFloat = 2
        func gap(_ frame: CGRect) -> CGFloat? {
            let distance: CGFloat
            switch direction {
            case .left: distance = current.minX - frame.maxX
            case .right: distance = frame.minX - current.maxX
            case .up: distance = frame.minY - current.maxY
            case .down: distance = current.minY - frame.maxY
            case .next, .previous: return nil
            }
            return distance >= -slack ? distance : nil
        }
        func overlaps(_ frame: CGRect) -> Bool {
            switch direction {
            case .left, .right: return frame.minY < current.maxY - slack && frame.maxY > current.minY + slack
            default: return frame.minX < current.maxX - slack && frame.maxX > current.minX + slack
            }
        }
        let candidates = frames.compactMap { entry in gap(entry.frame).map { (entry.id, $0, overlaps(entry.frame)) } }
        let lined = candidates.filter { $0.2 }
        return (lined.isEmpty ? candidates : lined).min { $0.1 < $1.1 }?.0
    }

    /// Whether closing `paneIDs` would drop unsaved work: a dirty tab no other pane shows.
    /// Moves the tabs with unsaved changes that only `paneIDs` show into `target`, before those
    /// panes close. Returns how many moved.
    private func keepUnsavedTabs(from paneIDs: [UUID], to target: UUID, in workspace: IDEWorkspace) -> Int {
        let closing = Set(paneIDs)
        var moved = 0
        for paneID in paneIDs {
            guard let pane = workspace.workbench.layout.findPane(id: paneID) else { continue }
            let kept = workspace.workbench.layout.flattenedPanes().filter { !closing.contains($0.id) }.flatMap(\.documents)
            let unsaved = pane.documents.filter { document in
                document.isDirty && !kept.contains { other in
                    other.id == document.id || (document.url != nil && other.url == document.url)
                }
            }
            for document in unsaved {
                workspace.tabs.moveTab(document.id, from: paneID, toPane: target)
                moved += 1
            }
        }
        return moved
    }

    private static func keptMessage(_ count: Int) -> String {
        count == 1 ? "Kept 1 unsaved tab" : "Kept \(count) unsaved tabs"
    }

    /// `:ls` and the project folder for relative paths in `:e`.
    private func answer(_ query: IDEVimHostQuery) -> String? {
        if query == .completionVisible { return isPopupVisible?() == true ? "1" : "0" }
        guard let workspace else { return nil }
        switch query {
        case .projectRoot:
            return workspace.project.rootURL?.path
        case .completionVisible:
            return isPopupVisible?() == true ? "1" : "0"
        case .tabList:
            let pane = workspace.workbench.activePane
            return pane.documents.enumerated().map { index, document in
                let current = document.id == pane.selectedDocumentID ? "%a" : "  "
                let dirty = document.isDirty ? " +" : ""
                return "\(index + 1) \(current) \"\(document.displayName)\"\(dirty)"
            }.joined(separator: "   ")
        }
    }
}

/// The system clipboard, for the unnamed register and `"+` / `"*`.
@MainActor
final class IDEVimPasteboardClipboard: IDEVimClipboard {
    func read() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    func write(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// `IDEVimBuffer` over a Penumbra `TextView`.
@MainActor
final class IDEVimTextViewBuffer: IDEVimBuffer {
    // The text view owns the controller that owns this buffer, so it outlives it.
    private unowned let textView: TextView
    private var regexCache: (key: String, regex: NSRegularExpression)?
    /// The document the text view shows: its id and file path. The workspace sets it for
    /// document editors; other editors (diffs, multibuffers) show one text and leave it nil.
    var document: (() -> (id: UUID, path: String?)?)?
    var onTextChange: ((IDEVimTextChange) -> Void)?

    init(textView: TextView) {
        self.textView = textView
        textView.addContentChangeObserver { [weak self] change in
            self?.onTextChange?(IDEVimTextChange(
                range: change.range,
                replacement: change.replacementText,
                start: (change.start.lineNumber, change.start.column),
                oldEnd: (change.oldEnd.lineNumber, change.oldEnd.column)
            ))
        }
    }

    var documentPath: String? { document?()?.path }
    var documentKey: String? { document?()?.id.uuidString }

    var length: Int { textView.documentLength }
    var lineCount: Int { max(1, textView.lineCount) }

    func row(at offset: Int) -> Int {
        textView.row(containingCharacterAt: offset)
    }

    func lineStart(_ row: Int) -> Int {
        textView.lineBounds(ofRow: row)?.start ?? length
    }

    func lineContentEnd(_ row: Int) -> Int {
        textView.lineBounds(ofRow: row)?.contentEnd ?? length
    }

    func lineEnd(_ row: Int) -> Int {
        textView.lineBounds(ofRow: row)?.end ?? length
    }

    func unit(at offset: Int) -> UInt16? {
        textView.utf16Unit(at: offset)
    }

    func text(in range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        return textView.text(in: range) ?? ""
    }

    var selections: [NSRange] {
        get {
            let ranges = textView.selectedRanges
            return ranges.isEmpty ? [textView.selectedRange] : ranges
        }
        set {
            guard let first = newValue.first else { return }
            if newValue.count == 1 {
                if textView.isMultiCursorActive {
                    textView.collapseMultiSelectionToPrimary()
                }
                textView.selectedRange = first
            } else {
                textView.selectedRanges = newValue
            }
        }
    }

    var isEditable: Bool { textView.isEditable }

    func replace(_ range: NSRange, with text: String) {
        textView.replace(range, withText: text)
    }

    func replace(_ edits: [(range: NSRange, text: String)]) {
        guard !edits.isEmpty else { return }
        if edits.count == 1, let edit = edits.first {
            textView.replace(edit.range, withText: edit.text)
            return
        }
        textView.replaceText(in: BatchReplaceSet(replacements: edits.map { .init(range: $0.range, text: $0.text) }))
    }

    func insertTyped(_ text: String) {
        textView.insertText(text)
    }

    func deleteBackward() {
        textView.deleteBackward()
    }

    func performEditGroup(_ body: () -> Void) {
        textView.performUndoStep(body)
    }

    func beginUndoStep() {
        textView.beginUndoStep()
    }

    func endUndoStep() {
        textView.endUndoStep()
    }

    func undo() {
        textView.endUndoStep()
        guard let manager = textView.undoManager, manager.canUndo else { return }
        manager.undo()
    }

    func redo() {
        textView.endUndoStep()
        guard let manager = textView.undoManager, manager.canRedo else { return }
        manager.redo()
    }

    var indentUnit: String {
        switch textView.indentStrategy {
        case .tab:
            return "\t"
        case .space(let length):
            return String(repeating: " ", count: max(1, length))
        }
    }

    var tabWidth: Int {
        switch textView.indentStrategy {
        case .tab(let length), .space(let length):
            return max(1, length)
        }
    }

    func reindent(rows: ClosedRange<Int>) {
        let start = lineStart(rows.lowerBound)
        let end = lineContentEnd(rows.upperBound)
        textView.selectedRange = NSRange(location: start, length: max(0, end - start))
        textView.reindentSelectedLines()
    }

    var visibleRows: ClosedRange<Int> {
        let height = textView.frame.height
        let top = max(0, textView.line(atYPosition: textView.contentOffset.y) - 1)
        guard height > 0 else { return top...top }
        let bottom = max(top, textView.line(atYPosition: textView.contentOffset.y + height - 1) - 1)
        return top...min(bottom, max(0, lineCount - 1))
    }

    func scroll(row: Int, to position: IDEVimScrollPosition) {
        let row = min(max(0, row), max(0, lineCount - 1))
        switch position {
        case .center:
            textView.scrollRangeToCenter(NSRange(location: lineStart(row), length: 0))
        case .top:
            setVerticalOffset(textView.yPosition(ofLine: row + 1))
        case .bottom:
            setVerticalOffset(textView.yPosition(ofLine: row + 2) - textView.frame.height)
        }
    }

    func scroll(lines: Int) {
        let top = visibleRows.lowerBound
        let target = min(max(0, top + lines), max(0, lineCount - 1))
        let delta = textView.yPosition(ofLine: target + 1) - textView.yPosition(ofLine: top + 1)
        setVerticalOffset(textView.contentOffset.y + delta)
    }

    private func setVerticalOffset(_ y: CGFloat) {
        let maxY = max(0, textView.contentSize.height - textView.frame.height)
        let clamped = min(max(0, y), maxY)
        textView.contentOffset = CGPoint(x: textView.contentOffset.x, y: clamped)
    }

    func find(pattern: String, caseSensitive: Bool, startGroup: Int?, from offset: Int, forward: Bool) -> NSRange? {
        let key = (caseSensitive ? "c" : "i") + pattern
        let regex: NSRegularExpression
        if let cached = regexCache, cached.key == key {
            regex = cached.regex
        } else {
            var options: NSRegularExpression.Options = [.anchorsMatchLines]
            if !caseSensitive { options.insert(.caseInsensitive) }
            guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            regexCache = (key, compiled)
            regex = compiled
        }
        // The whole text is read once per search; matching on it is what Find does too.
        let text = textView.text as NSString
        let total = text.length
        let options: NSRegularExpression.MatchingOptions = [.withTransparentBounds, .withoutAnchoringBounds]
        if forward {
            let start = min(total, max(0, offset + 1))
            guard start <= total else { return nil }
            return regex.firstMatch(in: text as String, options: options,
                                    range: NSRange(location: start, length: total - start))
                .map { IDEVimRegex.matchRange($0, startGroup: startGroup) }
        }
        var found: NSRange?
        regex.enumerateMatches(in: text as String, options: options, range: NSRange(location: 0, length: total)) { match, _, stop in
            guard let match else { return }
            let range = IDEVimRegex.matchRange(match, startGroup: startGroup)
            if range.location >= offset {
                stop.pointee = true
                return
            }
            found = range
        }
        return found
    }
}
