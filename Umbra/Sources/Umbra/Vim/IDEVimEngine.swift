import Foundation

/// The command line at the bottom while `:`, `/` or `?` is being typed.
struct IDEVimCommandLine: Equatable {
    var prefix: Character
    var text: String
    /// The command waiting for a search pattern (`d/foo<CR>`, `3/foo<CR>`).
    var pending: IDEVimCommand?
}

/// Vim's interpreter: takes keys, keeps the mode and the state between keys, and edits through
/// an `IDEVimBuffer`. It has no AppKit in it, so tests drive it with a string buffer.
///
/// In insert mode it takes only Escape and a few Control chords and lets the editor type
/// everything else (so auto-pairs, completion and multi-caret typing keep working); `handle(_:)`
/// returns false for those keys. `handleOrType(_:)` types them itself, for macros and tests.
@MainActor
final class IDEVimEngine: IDEVimMotionContext {
    let buffer: IDEVimBuffer
    let registers: IDEVimRegisters
    let fileMarks: IDEVimFileMarks
    /// Mappings and options (`:nmap`, `:set ignorecase`), shared by every editor.
    let configuration: IDEVimConfiguration
    /// Tells this engine's file marks from other editors' (see `IDEVimFileMarks`).
    let id = UUID()

    var onModeChange: ((IDEVimMode) -> Void)?
    var onStatusChange: (() -> Void)?
    /// Runs an editor feature (save, go to definition…). Returns false when the host has none.
    var performHostAction: ((IDEVimHostAction) -> Bool)?
    /// Reads something back from the host (`:ls`, the project folder); nil when it can't.
    var hostQuery: ((IDEVimHostQuery) -> String?)?

    // Settable from the engine's other files; nothing outside the engine sets them.
    var mode: IDEVimMode = .normal {
        didSet {
            if mode != oldValue { onModeChange?(mode) }
        }
    }
    var pendingKeys: [IDEVimKey] = []
    var commandLine: IDEVimCommandLine?
    var message: String?
    var recordingRegister: Character?

    // IDEVimMotionContext
    var lastFind: (character: Character, forward: Bool, till: Bool)?
    var lastSearch: (pattern: String, forward: Bool)?
    var desiredColumn: Int?

    // Visual mode
    var visualAnchor = 0
    var visualHead = 0
    var blockToLineEnd = false
    var lastVisual: (anchor: Int, head: Int, kind: IDEVimVisualKind, toLineEnd: Bool)? {
        didSet { lastVisualDocument = buffer.documentKey }
    }
    /// The document `lastVisual` was made in: one editor shows each tab of its pane in turn.
    var lastVisualDocument: String?

    // Marks are kept as row and column and move with the edits as Vim's do (by lines). They are
    // kept per document, since an editor shows each tab of its pane in turn.
    var marksByDocument: [String: [Character: (row: Int, column: Int)]] = [:]
    var marks: [Character: (row: Int, column: Int)] {
        get { marksByDocument[buffer.documentKey ?? ""] ?? [:] }
        set { marksByDocument[buffer.documentKey ?? ""] = newValue }
    }

    // The selections this engine last set, to notice a click or drag that changed them.
    var lastSetSelections: [NSRange] = []

    // Insert mode
    struct InsertSession {
        var start: Int
        /// The stretches of text typed in this insert, oldest first; edits elsewhere (an import
        /// added at the top) start their own, so `.` repeats the one the caret ends in.
        var runs: [NSRange] = []
        var command: IDEVimCommand?
        var kind: IDEVimInsertKind?
        var count: Int
        var multiCaret: Bool
        var returnsToNormalAfterCommand = false
    }
    var insertSession: InsertSession?
    var replaceStack: [(offset: Int, original: String, insertedLength: Int)] = []
    var awaitingInsertRegister = false
    /// ⌃O in insert mode: run one normal-mode command, then go back to inserting.
    var oneCommandFromInsert = false

    // Repeat and macros
    var lastChange: (command: IDEVimCommand, inserted: String?)?
    var isRepeating = false
    var replayDepth = 0
    var recordedKeys: [IDEVimKey] = []
    var lastPlayedMacro: Character?
    var lastSubstitute: (pattern: String, replacement: String, flags: String)?
    /// While `:g` runs: the starts of the rows still to visit, moved with each edit; a row that
    /// an edit removes drops out, as in Vim.
    var globalRows: [Int]?
    var commandHistory: [String] = []
    var searchHistory: [String] = []
    var historyIndex: Int?
    var awaitingCommandLineRegister = false

    // Mappings (see IDEVimEngine+Mapping.swift)
    /// Typed keys held while they may still become a longer mapping.
    var mapBuffer: [IDEVimKey] = []
    /// How deep in mappings' right sides the keys being read are.
    var mapDepth = 0
    /// Above zero while keys must not be mapped (`:normal!`).
    var mappingSuppressed = 0
    /// Counts the waits for more keys, so a late timeout for keys already run does nothing.
    var mapTimeoutGeneration = 0
    /// Asks the host to call `mapTimeoutElapsed(generation:)` after the given time.
    var onMapTimeoutRequest: ((Duration, Int) -> Void)?

    static let maxReplayDepth = 50
    static let maxCount = 10_000

    init(
        buffer: IDEVimBuffer,
        registers: IDEVimRegisters? = nil,
        fileMarks: IDEVimFileMarks? = nil,
        configuration: IDEVimConfiguration? = nil
    ) {
        self.buffer = buffer
        self.registers = registers ?? IDEVimRegisters()
        self.fileMarks = fileMarks ?? IDEVimFileMarks()
        self.configuration = configuration ?? IDEVimConfiguration()
        lastSetSelections = buffer.selections
        buffer.onTextChange = { [weak self] change in
            self?.textDidChange(change)
        }
    }

    // MARK: - Following edits

    /// Moves what the engine keeps as positions (marks, the last visual selection, the text
    /// typed so far in insert mode) for one change to the text.
    func textDidChange(_ change: IDEVimTextChange) {
        var moved = marks
        for (name, position) in moved {
            moved[name] = change.moved(position)
        }
        marks = moved
        if let path = buffer.documentPath {
            fileMarks.follow(change, in: path, owner: id)
        }
        if var visual = lastVisual, lastVisualDocument == buffer.documentKey {
            visual.anchor = change.moved(visual.anchor)
            visual.head = change.moved(visual.head)
            lastVisual = visual
        }
        if let rows = globalRows {
            globalRows = Self.movedGlobalRows(rows, after: change)
        }
        if var session = insertSession {
            if session.runs.isEmpty { session.runs = [NSRange(location: session.start, length: 0)] }
            session.runs = Self.runs(session.runs, after: change)
            // A block insert types at its first caret, so text put there stays after the start.
            if !(session.multiCaret && change.range.location == session.start && change.range.length == 0) {
                session.start = change.moved(session.start)
            }
            insertSession = session
        }
    }

    /// `runs` after `change`: a change that touches runs merges with them into one run, which
    /// becomes the newest; one that touches none starts a run of its own.
    static func runs(_ runs: [NSRange], after change: IDEVimTextChange) -> [NSRange] {
        let range = change.range
        var touched: [NSRange] = []
        var kept: [NSRange] = []
        for run in runs {
            if range.location <= NSMaxRange(run), NSMaxRange(range) >= run.location {
                touched.append(run)
            } else if NSMaxRange(range) <= run.location {
                kept.append(NSRange(location: run.location + change.delta, length: run.length))
            } else {
                kept.append(run)
            }
        }
        let merged: NSRange
        if touched.isEmpty {
            merged = NSRange(location: range.location, length: change.replacementLength)
        } else {
            let low = min(range.location, touched.map(\.location).min() ?? range.location)
            let high = max(NSMaxRange(range), touched.map { NSMaxRange($0) }.max() ?? 0) + change.delta
            merged = NSRange(location: low, length: max(0, high - low))
        }
        kept.append(merged)
        return Array(kept.suffix(8))
    }

    // MARK: - Status

    /// What the status bar shows after the mode: the command line while one is typed, else a
    /// macro being recorded, the keys of an unfinished command and the last message.
    var statusDetail: String {
        if let commandLine {
            return String(commandLine.prefix) + commandLine.text
        }
        var parts: [String] = []
        if let recordingRegister { parts.append("recording @\(recordingRegister)") }
        if !pendingKeys.isEmpty || !mapBuffer.isEmpty {
            parts.append(IDEVimKey.notation(pendingKeys + mapBuffer))
        }
        if let message { parts.append(message) }
        return parts.joined(separator: "  ")
    }

    func noteSearchMessage(_ message: String) {
        self.message = message
    }

    func setMessage(_ text: String?) {
        message = text
    }

    func searchIsCaseSensitive(_ pattern: String) -> Bool {
        configuration.searchIsCaseSensitive(pattern)
    }

    func notify() {
        onStatusChange?()
    }

    // MARK: - Keys

    /// Handles one key. Returns false when the editor should handle it instead (typing in
    /// insert mode, ⌘ shortcuts, Escape with nothing to cancel).
    @discardableResult
    func handle(_ key: IDEVimKey) -> Bool {
        recordForMacro(key)
        let handled = mapAndDispatch(key, typeIfUnhandled: false)
        notify()
        return handled
    }

    /// Handles a key and, when the engine leaves it to the editor, does what the editor would:
    /// types it in insert mode. Macros and `.` replay keys through this.
    func handleOrType(_ key: IDEVimKey) {
        recordForMacro(key)
        _ = mapAndDispatch(key, typeIfUnhandled: true)
        notify()
    }

    /// A macro keeps the keys as typed, before mappings, as Vim's does.
    private func recordForMacro(_ key: IDEVimKey) {
        if recordingRegister != nil, replayDepth == 0, mapDepth == 0 {
            recordedKeys.append(key)
        }
    }

    /// One key past the mappings. When the engine leaves it to the editor and `type` is set,
    /// it is typed here (keys held for a mapping, a mapping's right side).
    func dispatchKey(_ key: IDEVimKey, type: Bool) -> Bool {
        let handled = dispatch(key)
        if !handled, type { typeKey(key) }
        return handled
    }

    /// What the editor does with a key Vim leaves to it, in insert and replace mode.
    private func typeKey(_ key: IDEVimKey) {
        guard mode == .insert || mode == .replace else {
            return
        }
        if let special = key.special {
            switch special {
            case .enter:
                buffer.insertTyped("\n")
            case .backspace:
                buffer.deleteBackward()
            case .tab:
                buffer.insertTyped(buffer.indentUnit)
            case .delete:
                let caret = buffer.cursor
                if caret < buffer.length {
                    buffer.replace(NSRange(location: caret, length: buffer.nextCharacter(after: caret) - caret), with: "")
                }
            case .left:
                let caret = buffer.cursor
                if caret > buffer.lineStart(buffer.row(at: caret)) {
                    setSelectionsRaw([NSRange(location: buffer.previousCharacter(before: caret), length: 0)])
                }
            case .right:
                let caret = buffer.cursor
                if caret < buffer.lineContentEnd(buffer.row(at: caret)) {
                    setSelectionsRaw([NSRange(location: buffer.nextCharacter(after: caret), length: 0)])
                }
            default:
                break
            }
        } else if !key.control, !key.isMappingOnly, !key.text.isEmpty {
            buffer.insertTyped(key.text)
        }
    }

    /// Feeds keys written in Vim's notation (`"d2w"`, `"ihello<Esc>"`).
    func feed(_ notation: String) {
        for key in IDEVimKey.parse(notation) {
            handleOrType(key)
        }
    }

    /// Back to normal mode with nothing pending (Vim mode turned on, the editor took focus).
    func reset() {
        if mode == .insert || mode == .replace {
            buffer.endUndoStep()
        }
        insertSession = nil
        pendingKeys = []
        commandLine = nil
        awaitingInsertRegister = false
        oneCommandFromInsert = false
        mapBuffer = []
        if mode != .normal {
            mode = .normal
        }
        let primary = buffer.selections.first ?? NSRange(location: 0, length: 0)
        setCursor(primary.location)
        notify()
    }

    private func dispatch(_ key: IDEVimKey) -> Bool {
        // A chord no mapping took (`<D-s>` held for a longer mapping that didn't come):
        // the menus and the editor have it.
        if key.isMappingOnly {
            return false
        }
        if commandLine != nil {
            handleCommandLineKey(key)
            return true
        }
        switch mode {
        case .insert:
            return handleInsertKey(key)
        case .replace:
            return handleReplaceKey(key)
        case .normal, .visual:
            syncFromBuffer()
            return handleCommandKey(key)
        }
    }

    private func handleCommandKey(_ key: IDEVimKey) -> Bool {
        if pendingKeys.isEmpty {
            message = nil
            // Escape with nothing to cancel belongs to the editor (find bar, multi-cursor, popups).
            if key.isEscape, mode == .normal {
                oneCommandFromInsert = false
                return false
            }
            if recordingRegister != nil, key.character == "q" {
                stopRecording()
                return true
            }
        }
        pendingKeys.append(key)
        switch IDEVimParser.parse(pendingKeys, visual: mode.isVisual) {
        case .incomplete:
            return true
        case .invalid:
            pendingKeys = []
            return true
        case .passThrough:
            let wasAlone = pendingKeys.count == 1
            pendingKeys = []
            return !wasAlone
        case .command(var command):
            pendingKeys = []
            if let count = command.count { command.count = min(count, Self.maxCount) }
            execute(command)
            if oneCommandFromInsert, mode == .normal, commandLine == nil, pendingKeys.isEmpty {
                oneCommandFromInsert = false
                enterInsert(at: buffer.cursor, command: nil, kind: nil, count: 1, openStep: true)
            }
            return true
        }
    }

    // MARK: - Selections

    /// Takes in a selection change the engine didn't make: a click, a drag, a jump by an editor
    /// command. A drag selection in normal mode starts visual mode, as in Zed.
    func syncFromBuffer() {
        let current = buffer.selections
        guard current != lastSetSelections else {
            return
        }
        let primary = current.first ?? NSRange(location: 0, length: 0)
        if mode.isVisual {
            if current.count == 1, primary.length == 0 {
                mode = .normal
                setCursor(primary.location)
            } else if current.count == 1 {
                if mode == .visual(.line) || mode == .visual(.block) { mode = .visual(.character) }
                visualAnchor = primary.location
                visualHead = buffer.previousCharacter(before: NSMaxRange(primary))
                lastSetSelections = current
            } else {
                lastSetSelections = current
            }
        } else if mode == .normal {
            if current.count == 1, primary.length > 0 {
                mode = .visual(.character)
                visualAnchor = primary.location
                visualHead = buffer.previousCharacter(before: NSMaxRange(primary))
                lastSetSelections = current
            } else if current.count == 1 {
                setCursor(primary.location)
            } else {
                lastSetSelections = current
            }
            desiredColumn = nil
        }
    }

    func setSelectionsRaw(_ ranges: [NSRange]) {
        buffer.selections = ranges
        lastSetSelections = buffer.selections
    }

    /// Puts the normal-mode cursor on the character at `offset` (never past a line's last one).
    func setCursor(_ offset: Int) {
        let clamped = buffer.length == 0 ? 0 : buffer.clampedCursor(offset)
        setSelectionsRaw([NSRange(location: clamped, length: 0)])
    }

    var cursor: Int {
        mode.isVisual ? visualHead : buffer.cursor
    }

    func applyVisualSelection() {
        guard case .visual(let kind) = mode else {
            return
        }
        let low = min(visualAnchor, visualHead)
        let high = max(visualAnchor, visualHead)
        switch kind {
        case .character:
            let end = min(buffer.length, buffer.nextCharacter(after: high))
            setSelectionsRaw([NSRange(location: low, length: max(0, end - low))])
        case .line:
            let first = buffer.row(at: low)
            let last = buffer.row(at: high)
            let start = buffer.lineStart(first)
            setSelectionsRaw([NSRange(location: start, length: buffer.lineEnd(last) - start)])
        case .block:
            setSelectionsRaw(blockRanges())
        }
    }

    /// The block selection's screen columns, first to last inclusive. A tab covers every column
    /// up to its tab stop, so a block that starts or ends inside one takes the whole tab.
    func blockColumns() -> (left: Int, right: Int) {
        let anchorFirst = buffer.displayColumn(of: visualAnchor)
        let headFirst = buffer.displayColumn(of: visualHead)
        let anchorLast = buffer.lastDisplayColumn(of: visualAnchor)
        let headLast = buffer.lastDisplayColumn(of: visualHead)
        return (min(anchorFirst, headFirst), max(anchorLast, headLast))
    }

    /// The block selection's range on each of its rows, top to bottom.
    func blockRanges() -> [NSRange] {
        let anchorRow = buffer.row(at: visualAnchor)
        let headRow = buffer.row(at: visualHead)
        let (left, right) = blockColumns()
        var ranges: [NSRange] = []
        for row in min(anchorRow, headRow)...max(anchorRow, headRow) {
            let start = buffer.offset(row: row, displayColumn: left)
            let end: Int
            if blockToLineEnd {
                end = buffer.lineContentEnd(row)
            } else {
                let last = buffer.offset(row: row, displayColumn: right)
                end = last < buffer.lineContentEnd(row) ? buffer.nextCharacter(after: last) : last
            }
            ranges.append(NSRange(location: start, length: max(0, end - start)))
        }
        return ranges
    }

    // MARK: - Marks

    func markOffset(_ name: Character) -> Int? {
        let position: (row: Int, column: Int)?
        switch name {
        case "`":
            position = marks["'"]
        case "<", ">":
            guard let lastVisual, lastVisualDocument == buffer.documentKey else {
                return nil
            }
            let low = min(lastVisual.anchor, lastVisual.head)
            let high = max(lastVisual.anchor, lastVisual.head)
            var offset = name == "<" ? low : high
            if lastVisual.kind == .line {
                let row = buffer.row(at: min(offset, buffer.length))
                offset = name == "<" ? buffer.lineStart(row) : buffer.lastCursorOffset(row)
            }
            return min(offset, buffer.length)
        default:
            if IDEVimFileMarks.isFileMark(name), let mark = fileMarks.mark(name) {
                // A file mark in another file is reached through `jumpToFileMark`.
                guard mark.path == buffer.documentPath else {
                    return nil
                }
                position = (mark.row, mark.column)
            } else {
                position = marks[name]
            }
        }
        guard let position else {
            return nil
        }
        let row = min(max(0, position.row), buffer.lastRow)
        return buffer.offset(row: row, column: position.column)
    }

    func setMark(_ name: Character, at offset: Int) {
        let row = buffer.row(at: min(offset, buffer.length))
        let column = offset - buffer.lineStart(row)
        if IDEVimFileMarks.isFileMark(name), let path = buffer.documentPath {
            fileMarks.set(name, .init(path: path, row: row, column: column, owner: id))
        } else {
            marks[name] = (row, column)
        }
    }

    /// `'A` or `` `A `` for a mark in another file: asks the host to open it there. Returns
    /// whether the motion was such a jump.
    func jumpToFileMark(_ motion: IDEVimMotion) -> Bool {
        guard case let .mark(name, linewise) = motion, IDEVimFileMarks.isFileMark(name),
              let mark = fileMarks.mark(name), mark.path != buffer.documentPath else { return false }
        if performHostAction?(.openFile(path: mark.path, row: mark.row, column: linewise ? nil : mark.column, split: nil)) != true {
            setMessage("Can't open \(mark.path)")
        }
        return true
    }

    /// Puts the cursor on `row` at `column` (nil: the row's first non-blank), clamped to the
    /// text. The host calls it once a file `:e` or a file mark opened has loaded.
    func place(row: Int, column: Int?) {
        if mode.isVisual { exitVisual() }
        let row = min(max(0, row), buffer.lastRow)
        setCursor(column.map { buffer.offset(row: row, column: $0) } ?? buffer.firstNonBlank(row))
        notify()
    }

    // MARK: - Execution

    func execute(_ command: IDEVimCommand) {
        let count = command.count
        switch command.action {
        case .move(let motion):
            move(motion, count: count)
        case let .operate(op, target):
            operate(op, target, command: command)
        case let .visualOperate(op, linewise):
            visualOperate(op, linewise: linewise, command: command)
        case .operatorSearch:
            openCommandLine(searchPrefix(of: command), pending: command)
        case .selectObject(let object):
            selectObject(object, count: count)
        case let .paste(after, cursorAfter):
            if mode.isVisual {
                visualPaste(register: command.register, keepRegister: !after)
            } else {
                paste(after: after, cursorAfter: cursorAfter, register: command.register, count: count)
            }
            recordChange(command)
        case .replaceCharacter(let character):
            if mode.isVisual { visualReplace(with: character) } else { replaceCharacters(with: character, count: count) }
            recordChange(command)
        case .toggleCaseCharacter:
            toggleCaseCharacters(count: count)
            recordChange(command)
        case .join(let spaces):
            if mode.isVisual {
                let rows = visualRows()
                exitVisual()
                join(fromRow: rows.lowerBound, lines: max(2, rows.count), spaces: spaces)
            } else {
                join(fromRow: buffer.row(at: buffer.cursor), lines: max(2, count ?? 2), spaces: spaces)
            }
            recordChange(command)
        case .insert(let kind):
            beginInsert(kind, command: command)
        case .replaceMode:
            buffer.beginUndoStep()
            replaceStack = []
            insertSession = InsertSession(start: buffer.cursor, command: nil, kind: nil, count: 1, multiCaret: false)
            mode = .replace
        case .visual(let kind):
            toggleVisual(kind)
        case .reselectVisual:
            reselectVisual()
        case .swapVisualEnds(let otherCorner):
            swapVisualEnds(otherCorner: otherCorner)
        case .blockInsert(let append):
            blockInsert(append: append, command: command)
        case .undo:
            for _ in 0..<max(1, count ?? 1) { buffer.undo() }
            afterUndo()
        case .redo:
            for _ in 0..<max(1, count ?? 1) { buffer.redo() }
            afterUndo()
        case .repeatLastChange:
            repeatLastChange(count: count)
        case .startRecording(let name):
            recordingRegister = name
            recordedKeys = []
        case .stopRecording:
            stopRecording()
        case .playMacro(let name):
            playMacro(name, count: count)
        case .setMark(let name):
            guard name.isLetter || "'`[]<>".contains(name) else {
                return
            }
            setMark(name == "`" ? "'" : name, at: cursor)
        case .increment(let sign):
            increment(by: sign * max(1, count ?? 1))
            recordChange(command)
        case .scroll(let scroll):
            self.scroll(scroll, count: count)
        case .commandLine(let prefix):
            if prefix == ":" {
                var initial = ""
                if mode.isVisual {
                    initial = "'<,'>"
                    exitVisual()
                } else if let count, count > 1 {
                    initial = ".,.+\(count - 1)"
                }
                openCommandLine(":", text: initial, pending: nil)
            } else {
                openCommandLine(prefix, pending: command)
            }
        case .repeatSubstitute:
            repeatSubstitute(onRows: currentRow...currentRow, keepFlags: false)
        case .deleteSurround(let character):
            deleteSurround(character, count: count)
            recordChange(command)
        case let .changeSurround(old, new):
            changeSurround(old, to: new, count: count)
            recordChange(command)
        case .visualSurround(let character):
            visualSurround(character)
        case .selectSearchMatch(let forward):
            selectSearchMatch(forward: forward)
        case .goToFile:
            goToFile()
        case .host(let action):
            runHost(action, count: count)
        case .escape:
            if mode.isVisual { exitVisual() }
        }
    }

    private func searchPrefix(of command: IDEVimCommand) -> Character {
        if case .operatorSearch(_, let forward) = command.action {
            return forward ? "/" : "?"
        }
        return "/"
    }

    var currentRow: Int { buffer.row(at: cursor) }

    func recordChange(_ command: IDEVimCommand, inserted: String? = nil) {
        guard !isRepeating, command.isRepeatable else {
            return
        }
        lastChange = (command, inserted)
    }

    func afterUndo() {
        if mode.isVisual { mode = .normal }
        let primary = buffer.selections.first ?? NSRange(location: 0, length: 0)
        setCursor(primary.location)
    }

    // MARK: - Motions

    func move(_ motion: IDEVimMotion, count: Int?) {
        let from = cursor
        if !mode.isVisual, jumpToFileMark(motion) {
            setMark("'", at: from)
            return
        }
        guard let target = IDEVimMotions.resolve(motion, from: from, count: count, in: buffer, context: self) else {
            return
        }
        if motion.isJump || isSearchMotion(motion) {
            setMark("'", at: from)
        }
        if motion.keepsDesiredColumn {
            if desiredColumn == nil { desiredColumn = buffer.displayColumn(of: from) }
        } else if motion == .lineEnd {
            desiredColumn = Int.max
        } else {
            desiredColumn = nil
        }
        if mode.isVisual {
            if mode == .visual(.block) {
                blockToLineEnd = motion == .lineEnd || (blockToLineEnd && motion.keepsDesiredColumn)
            }
            visualHead = buffer.length == 0 ? 0 : clampedVisual(target.offset)
            applyVisualSelection()
        } else {
            setCursor(target.offset)
        }
    }

    private func isSearchMotion(_ motion: IDEVimMotion) -> Bool {
        switch motion {
        case .searchNext, .searchWord:
            return true
        default:
            return false
        }
    }

    /// In visual mode the head may sit on a line's last character, or the line's start when empty.
    private func clampedVisual(_ offset: Int) -> Int {
        buffer.clampedCursor(offset)
    }

    // MARK: - Visual mode

    func enterVisual(_ kind: IDEVimVisualKind) {
        visualAnchor = buffer.cursor
        visualHead = buffer.cursor
        blockToLineEnd = false
        mode = .visual(kind)
        applyVisualSelection()
    }

    func toggleVisual(_ kind: IDEVimVisualKind) {
        if mode == .visual(kind) {
            exitVisual()
        } else if mode.isVisual {
            mode = .visual(kind)
            applyVisualSelection()
        } else {
            enterVisual(kind)
        }
    }

    func exitVisual(cursorAt offset: Int? = nil) {
        guard case .visual(let kind) = mode else {
            return
        }
        lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
        mode = .normal
        setCursor(offset ?? visualHead)
    }

    func reselectVisual() {
        guard let lastVisual else {
            return
        }
        let length = buffer.length
        visualAnchor = min(lastVisual.anchor, length)
        visualHead = min(lastVisual.head, length)
        blockToLineEnd = lastVisual.toLineEnd
        mode = .visual(lastVisual.kind)
        applyVisualSelection()
    }

    func swapVisualEnds(otherCorner: Bool) {
        if otherCorner, mode == .visual(.block) {
            // The head moves to the block's other side on its own row, and the anchor to the
            // head's old side on its row.
            let anchorRow = buffer.row(at: visualAnchor)
            let headRow = buffer.row(at: visualHead)
            let (left, right) = blockColumns()
            let headOnLeft = buffer.displayColumn(of: visualHead) <= buffer.displayColumn(of: visualAnchor)
            visualHead = buffer.clampedCursor(buffer.offset(row: headRow, displayColumn: headOnLeft ? right : left))
            visualAnchor = buffer.clampedCursor(buffer.offset(row: anchorRow, displayColumn: headOnLeft ? left : right))
        } else {
            swap(&visualAnchor, &visualHead)
        }
        applyVisualSelection()
    }

    func visualRows() -> ClosedRange<Int> {
        let first = buffer.row(at: min(visualAnchor, visualHead))
        let last = buffer.row(at: max(visualAnchor, visualHead))
        return first...last
    }

    func selectObject(_ object: IDEVimTextObject, count: Int?) {
        guard let found = IDEVimTextObjects.range(of: object, at: visualHead, count: count ?? 1, in: buffer) else {
            return
        }
        let range = found.range
        if found.linewise {
            mode = .visual(.line)
            let firstRow = buffer.row(at: range.location)
            let lastRow = buffer.row(at: max(range.location, NSMaxRange(range) - 1))
            if visualAnchor == visualHead {
                visualAnchor = buffer.lineStart(firstRow)
            } else {
                visualAnchor = min(visualAnchor, buffer.lineStart(firstRow))
            }
            visualHead = buffer.lastCursorOffset(lastRow)
        } else {
            if mode != .visual(.character) { mode = .visual(.character) }
            let end = range.length > 0 ? buffer.previousCharacter(before: NSMaxRange(range)) : range.location
            if visualAnchor == visualHead || visualAnchor > range.location {
                visualAnchor = range.location
            }
            visualHead = end
        }
        applyVisualSelection()
    }

    // MARK: - Macros and repeat

    func stopRecording() {
        guard let name = recordingRegister else {
            return
        }
        // The `q` that stopped the recording isn't part of it.
        if recordedKeys.last?.character == "q" { recordedKeys.removeLast() }
        registers.setMacro(IDEVimKey.notation(recordedKeys), named: name)
        recordingRegister = nil
        recordedKeys = []
    }

    func playMacro(_ name: Character, count: Int?) {
        if name == ":" {
            let last = registers.lastCommandLine
            guard !last.isEmpty else {
                return
            }
            for _ in 0..<max(1, count ?? 1) { runEx(last) }
            return
        }
        let resolved: Character
        if name == "@" {
            guard let lastPlayedMacro else {
                message = "No previously used register"
                return
            }
            resolved = lastPlayedMacro
        } else {
            resolved = name
        }
        guard replayDepth < Self.maxReplayDepth else {
            return
        }
        guard let register = registers.read(resolved) else {
            return
        }
        lastPlayedMacro = resolved
        var keys = IDEVimKey.parse(register.text)
        if register.kind == .linewise, keys.last?.special != .enter, register.text.hasSuffix("\n") {
            keys = IDEVimKey.parse(String(register.text.dropLast()))
            keys.append(.enter)
        }
        replayDepth += 1
        defer { replayDepth -= 1 }
        for _ in 0..<max(1, count ?? 1) {
            for key in keys {
                handleOrType(key)
            }
        }
        flushPendingMapping()
    }

    func repeatLastChange(count: Int?) {
        guard let last = lastChange else {
            return
        }
        var command = last.command
        if let count { command.count = count }
        isRepeating = true
        defer { isRepeating = false }
        buffer.performEditGroup {
            execute(command)
            if mode == .insert || mode == .replace {
                if let text = last.inserted, !text.isEmpty {
                    let caret = buffer.cursor
                    buffer.replace(NSRange(location: caret, length: 0), with: text)
                    setSelectionsRaw([NSRange(location: caret + (text as NSString).length, length: 0)])
                }
                exitInsert()
            }
        }
        if let count { lastChange?.command.count = count }
    }

    // MARK: - Scrolling

    func scroll(_ scroll: IDEVimScroll, count: Int?) {
        let row = currentRow
        switch scroll {
        case let .cursorRow(position, firstNonBlank):
            let target = count.map { min(max(0, $0 - 1), buffer.lastRow) } ?? row
            buffer.scroll(row: target, to: position)
            if firstNonBlank || count != nil {
                moveCursorTo(buffer.firstNonBlank(target))
            }
        case .lines(let lines):
            let amount = lines * max(1, count ?? 1)
            let visible = buffer.visibleRows
            buffer.scroll(lines: amount)
            let low = max(0, visible.lowerBound + amount)
            let high = min(buffer.lastRow, visible.upperBound + amount)
            if row < low { moveCursorTo(buffer.offset(row: min(low, buffer.lastRow), column: buffer.column(of: cursor))) }
            if row > high, high >= 0 { moveCursorTo(buffer.offset(row: max(high, 0), column: buffer.column(of: cursor))) }
        case .pages(let pages):
            let visible = buffer.visibleRows
            let amount = max(1, visible.count - 2) * pages * max(1, count ?? 1)
            buffer.scroll(lines: amount)
            let target = min(max(0, row + amount), buffer.lastRow)
            moveCursorTo(buffer.firstNonBlank(target))
        case .halfPage(let down):
            let visible = buffer.visibleRows
            let half = max(1, count ?? (visible.count / 2))
            buffer.scroll(lines: down ? half : -half)
            move(down ? .screenDownHalf : .screenUpHalf, count: count)
        }
    }

    private func moveCursorTo(_ offset: Int) {
        if mode.isVisual {
            visualHead = clampedVisual(offset)
            applyVisualSelection()
        } else {
            setCursor(offset)
        }
    }

    // MARK: - Host

    func runHost(_ action: IDEVimHostAction, count: Int?) {
        switch action {
        case .toggleComment:
            commentRows(currentRow...min(buffer.lastRow, currentRow + max(1, count ?? 1) - 1))
            return
        case .nextProblem, .previousProblem, .nextChange, .previousChange, .selectTab(.previous):
            if mode.isVisual { exitVisual() }
            for _ in 0..<max(1, count ?? 1) { _ = performHostAction?(action) }
        case .selectTab(.next) where count != nil:
            // `3gt` goes to the third tab; `gt` to the next.
            if mode.isVisual { exitVisual() }
            _ = performHostAction?(.selectTab(.number(count ?? 1)))
        default:
            if mode.isVisual { exitVisual() }
            if performHostAction?(action) != true {
                message = "Not available here"
            }
        }
        lastSetSelections = []
        syncFromBuffer()
    }

    func commentRows(_ rows: ClosedRange<Int>) {
        if mode.isVisual { exitVisual() }
        let start = buffer.lineStart(rows.lowerBound)
        setSelectionsRaw([NSRange(location: start, length: buffer.lineContentEnd(rows.upperBound) - start)])
        _ = performHostAction?(.toggleComment)
        setCursor(buffer.firstNonBlank(min(rows.lowerBound, buffer.lastRow)))
    }
}
