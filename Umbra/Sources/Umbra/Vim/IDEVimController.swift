import AppKit
import ObjectiveC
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

    private(set) var isEnabled = false

    private init(textView: TextView) {
        self.textView = textView
        engine = IDEVimEngine(buffer: IDEVimTextViewBuffer(textView: textView), registers: Self.sharedRegisters)
        engine.onModeChange = { [weak self] _ in
            self?.applyCaretShape()
        }
        engine.onStatusChange = { [weak self] in
            self?.publishStatus()
        }
        engine.performHostAction = { [weak self] action in
            self?.perform(action) ?? false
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
        guard event.type == .keyDown, let key = Self.key(for: event) else { return false }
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

    init(textView: TextView) {
        self.textView = textView
    }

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

    func find(pattern: String, caseSensitive: Bool, from offset: Int, forward: Bool) -> NSRange? {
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
                                    range: NSRange(location: start, length: total - start))?.range
        }
        var found: NSRange?
        regex.enumerateMatches(in: text as String, options: options, range: NSRange(location: 0, length: total)) { match, _, stop in
            guard let range = match?.range else { return }
            if range.location >= offset {
                stop.pointee = true
                return
            }
            found = range
        }
        return found
    }
}
