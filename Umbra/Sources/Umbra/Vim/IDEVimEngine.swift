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

    var onModeChange: ((IDEVimMode) -> Void)?
    var onStatusChange: (() -> Void)?
    /// Runs an editor feature (save, go to definition…). Returns false when the host has none.
    var performHostAction: ((IDEVimHostAction) -> Bool)?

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
    var defaultCaseSensitive = true

    // Visual mode
    var visualAnchor = 0
    var visualHead = 0
    var blockToLineEnd = false
    var lastVisual: (anchor: Int, head: Int, kind: IDEVimVisualKind, toLineEnd: Bool)?

    // Marks are kept as row and column, so edits on other lines move them less.
    var marks: [Character: (row: Int, column: Int)] = [:]

    // The selections this engine last set, to notice a click or drag that changed them.
    var lastSetSelections: [NSRange] = []

    // Insert mode
    struct InsertSession {
        var start: Int
        var lengthBefore: Int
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
    var commandHistory: [String] = []
    var searchHistory: [String] = []
    var historyIndex: Int?
    var awaitingCommandLineRegister = false

    static let maxReplayDepth = 50
    static let maxCount = 10_000

    init(buffer: IDEVimBuffer, registers: IDEVimRegisters? = nil) {
        self.buffer = buffer
        self.registers = registers ?? IDEVimRegisters()
        lastSetSelections = buffer.selections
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
        if !pendingKeys.isEmpty { parts.append(IDEVimKey.notation(pendingKeys)) }
        if let message { parts.append(message) }
        return parts.joined(separator: "  ")
    }

    func noteSearchMessage(_ message: String) {
        self.message = message
    }

    func setMessage(_ text: String?) {
        message = text
    }

    private func notify() {
        onStatusChange?()
    }

    // MARK: - Keys

    /// Handles one key. Returns false when the editor should handle it instead (typing in
    /// insert mode, ⌘ shortcuts, Escape with nothing to cancel).
    @discardableResult
    func handle(_ key: IDEVimKey) -> Bool {
        if recordingRegister != nil, replayDepth == 0 {
            recordedKeys.append(key)
        }
        let handled = dispatch(key)
        notify()
        return handled
    }

    /// Handles a key and, when the engine leaves it to the editor, does what the editor would:
    /// types it in insert mode. Macros and `.` replay keys through this.
    func handleOrType(_ key: IDEVimKey) {
        if handle(key) { return }
        guard mode == .insert || mode == .replace else { return }
        if let special = key.special {
            switch special {
            case .enter: buffer.insertTyped("\n")
            case .backspace: buffer.deleteBackward()
            case .tab: buffer.insertTyped(buffer.indentUnit)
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
        } else if !key.control, !key.text.isEmpty {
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
        if mode != .normal {
            mode = .normal
        }
        let primary = buffer.selections.first ?? NSRange(location: 0, length: 0)
        setCursor(primary.location)
        notify()
    }

    private func dispatch(_ key: IDEVimKey) -> Bool {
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
        guard current != lastSetSelections else { return }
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
        guard case .visual(let kind) = mode else { return }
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

    /// The block selection's range on each of its rows, top to bottom. Columns count UTF-16 units,
    /// so a tab counts as one column.
    func blockRanges() -> [NSRange] {
        let anchorRow = buffer.row(at: visualAnchor)
        let headRow = buffer.row(at: visualHead)
        let anchorColumn = visualAnchor - buffer.lineStart(anchorRow)
        let headColumn = visualHead - buffer.lineStart(headRow)
        let left = min(anchorColumn, headColumn)
        let right = max(anchorColumn, headColumn)
        var ranges: [NSRange] = []
        for row in min(anchorRow, headRow)...max(anchorRow, headRow) {
            let start = buffer.offset(row: row, column: left)
            let end: Int
            if blockToLineEnd {
                end = buffer.lineContentEnd(row)
            } else {
                let lastColumn = buffer.offset(row: row, column: right)
                end = lastColumn < buffer.lineContentEnd(row) ? buffer.nextCharacter(after: lastColumn) : lastColumn
            }
            ranges.append(NSRange(location: start, length: max(0, end - start)))
        }
        return ranges
    }

    // MARK: - Marks

    func markOffset(_ name: Character) -> Int? {
        let position: (row: Int, column: Int)?
        switch name {
        case "`": position = marks["'"]
        case "<", ">":
            guard let lastVisual else { return nil }
            let low = min(lastVisual.anchor, lastVisual.head)
            let high = max(lastVisual.anchor, lastVisual.head)
            var offset = name == "<" ? low : high
            if lastVisual.kind == .line {
                let row = buffer.row(at: min(offset, buffer.length))
                offset = name == "<" ? buffer.lineStart(row) : buffer.lastCursorOffset(row)
            }
            return min(offset, buffer.length)
        default:
            position = marks[name]
        }
        guard let position else { return nil }
        let row = min(position.row, buffer.lastRow)
        return buffer.offset(row: row, column: position.column)
    }

    func setMark(_ name: Character, at offset: Int) {
        let row = buffer.row(at: min(offset, buffer.length))
        marks[name] = (row, offset - buffer.lineStart(row))
    }

    // MARK: - Execution

    func execute(_ command: IDEVimCommand) {
        let count = command.count
        switch command.action {
        case .move(let motion):
            move(motion, count: count)
        case .operate(let op, let target):
            operate(op, target, command: command)
        case .visualOperate(let op, let linewise):
            visualOperate(op, linewise: linewise, command: command)
        case .operatorSearch:
            openCommandLine(searchPrefix(of: command), pending: command)
        case .selectObject(let object):
            selectObject(object, count: count)
        case .paste(let after, let cursorAfter):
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
            insertSession = InsertSession(start: buffer.cursor, lengthBefore: buffer.length, command: nil, kind: nil, count: 1, multiCaret: false)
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
            guard name.isLetter || "'`[]<>".contains(name) else { return }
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
        case .host(let action):
            runHost(action, count: count)
        case .escape:
            if mode.isVisual { exitVisual() }
        }
    }

    private func searchPrefix(of command: IDEVimCommand) -> Character {
        if case .operatorSearch(_, let forward) = command.action { return forward ? "/" : "?" }
        return "/"
    }

    var currentRow: Int { buffer.row(at: cursor) }

    func recordChange(_ command: IDEVimCommand, inserted: String? = nil) {
        guard !isRepeating, command.isRepeatable else { return }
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
        guard let target = IDEVimMotions.resolve(motion, from: from, count: count, in: buffer, context: self) else {
            return
        }
        if motion.isJump || isSearchMotion(motion) {
            setMark("'", at: from)
        }
        if motion.keepsDesiredColumn {
            if desiredColumn == nil { desiredColumn = buffer.column(of: from) }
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
        case .searchNext, .searchWord: return true
        default: return false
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
        guard case .visual(let kind) = mode else { return }
        lastVisual = (visualAnchor, visualHead, kind, blockToLineEnd)
        mode = .normal
        setCursor(offset ?? visualHead)
    }

    func reselectVisual() {
        guard let lastVisual else { return }
        let length = buffer.length
        visualAnchor = min(lastVisual.anchor, length)
        visualHead = min(lastVisual.head, length)
        blockToLineEnd = lastVisual.toLineEnd
        mode = .visual(lastVisual.kind)
        applyVisualSelection()
    }

    func swapVisualEnds(otherCorner: Bool) {
        if otherCorner, mode == .visual(.block) {
            let anchorRow = buffer.row(at: visualAnchor)
            let headRow = buffer.row(at: visualHead)
            let anchorColumn = buffer.column(of: visualAnchor)
            let headColumn = buffer.column(of: visualHead)
            visualAnchor = buffer.offset(row: anchorRow, column: headColumn)
            visualHead = buffer.offset(row: headRow, column: anchorColumn)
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
        guard let found = IDEVimTextObjects.range(of: object, at: visualHead, count: count ?? 1, in: buffer) else { return }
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
        guard let name = recordingRegister else { return }
        // The `q` that stopped the recording isn't part of it.
        if recordedKeys.last?.character == "q" { recordedKeys.removeLast() }
        registers.setMacro(IDEVimKey.notation(recordedKeys), named: name)
        recordingRegister = nil
        recordedKeys = []
    }

    func playMacro(_ name: Character, count: Int?) {
        if name == ":" {
            let last = registers.lastCommandLine
            guard !last.isEmpty else { return }
            for _ in 0..<max(1, count ?? 1) { runEx(last) }
            return
        }
        let resolved: Character
        if name == "@" {
            guard let lastPlayedMacro else { message = "No previously used register"; return }
            resolved = lastPlayedMacro
        } else {
            resolved = name
        }
        guard replayDepth < Self.maxReplayDepth else { return }
        guard let register = registers.read(resolved) else { return }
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
    }

    func repeatLastChange(count: Int?) {
        guard let last = lastChange else { return }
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
        case .cursorRow(let position, let firstNonBlank):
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
        case .nextProblem, .previousProblem, .nextChange, .previousChange:
            if mode.isVisual { exitVisual() }
            for _ in 0..<max(1, count ?? 1) { _ = performHostAction?(action) }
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
