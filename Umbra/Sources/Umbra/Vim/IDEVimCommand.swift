import Foundation

enum IDEVimVisualKind: Equatable {
    case character, line, block
}

enum IDEVimMode: Equatable {
    case normal
    case insert
    case replace
    case visual(IDEVimVisualKind)

    var isVisual: Bool {
        if case .visual = self { return true }
        return false
    }

    /// The word the status bar shows.
    var label: String {
        switch self {
        case .normal: return "NORMAL"
        case .insert: return "INSERT"
        case .replace: return "REPLACE"
        case .visual(.character): return "VISUAL"
        case .visual(.line): return "VISUAL LINE"
        case .visual(.block): return "VISUAL BLOCK"
        }
    }
}

enum IDEVimOperator: Equatable {
    case delete, change, yank
    case indent, outdent, reindent
    case lowercase, uppercase, toggleCase
    case comment
    /// `ys{motion}{char}`: puts the character's pair around the text (vim-surround).
    case surround(Character)

    /// The key or keys that, typed again, make the operator act on whole lines (`dd`, `g~~`).
    var lineKeys: [String] {
        switch self {
        case .delete: return ["d"]
        case .change: return ["c"]
        case .yank: return ["y"]
        case .indent: return [">"]
        case .outdent: return ["<"]
        case .reindent: return ["="]
        case .lowercase: return ["u", "gu"]
        case .uppercase: return ["U", "gU"]
        case .toggleCase: return ["~", "g~"]
        case .comment: return ["c", "gc"]
        case .surround: return ["s"]
        }
    }
}

/// What an operator acts on.
enum IDEVimOperatorTarget: Equatable {
    case motion(IDEVimMotion)
    case object(IDEVimTextObject)
    /// The current line and `count - 1` below it (`dd`, `3>>`).
    case lines
    /// A visual selection being repeated with `.`: as many lines (linewise) or characters on one
    /// line as the selection had.
    case visualRepeat(kind: IDEVimVisualKind, lines: Int, columns: Int)
    /// The next match of the last search, or the one under the cursor (`dgn`, `cgn`).
    case searchMatch(forward: Bool)
}

enum IDEVimInsertKind: Equatable {
    case before          // i
    case after           // a
    case lineStart       // I
    case lineEnd         // A
    case lineBelow       // o
    case lineAbove       // O
    case lastInsert      // gi
    case column0         // gI in Vim; Umbra keeps gI for Go to Implementation, as Zed does
}

enum IDEVimScroll: Equatable {
    case cursorRow(IDEVimScrollPosition, firstNonBlank: Bool)   // zt zz zb, z<CR> z. z-
    case lines(Int)                                             // ⌃e ⌃y
    case pages(Int)                                             // ⌃f ⌃b
    case halfPage(down: Bool)                                   // ⌃d ⌃u
}

/// Editor features Vim keys reach through the host (Zed's g-commands, :w, :q).
enum IDEVimHostAction: Equatable {
    case save
    case saveAll
    case close(force: Bool)
    case saveAndClose
    case closeAll(force: Bool)
    case goToDefinition
    case goToDeclaration
    case goToTypeDefinition
    case goToImplementation
    case findUsages
    case hover
    case codeActions
    case rename
    case toggleComment
    case nextProblem
    case previousProblem
    case nextChange
    case previousChange
    case fold
    case unfold
    case toggleFold
    case foldAll
    case unfoldAll
    case navigateBack
    case navigateForward
    case dismissPopups
    /// `:e file`, `:sp file`, `:vs file`, `'A` in another file. `path` is absolute; `row` and
    /// `column` (zero-based) place the caret, nil for where the file was left.
    case openFile(path: String, row: Int?, column: Int?, split: IDEVimSplit?)
    /// `:e` and `:e!`: read the file again; without `force`, only when it has no unsaved changes.
    case reloadFile(force: Bool)
    /// `:enew`, `:new`, `:vnew`.
    case newFile(split: IDEVimSplit?)
    /// `:sp`, `:vs`, `⌃W s`, `⌃W v`: the current file in a new split.
    case split(IDEVimSplit)
    /// `gt`, `gT`, `:bn`, `:bp`, `:b 3`, `:b name`.
    case selectTab(IDEVimTabTarget)
    /// `⌃W h/j/k/l/w/W`.
    case focusPane(IDEVimPaneDirection)
    /// `⌃W c`, `:close`.
    case closePane
    /// `⌃W o`, `:only`.
    case onlyPane
    /// `:source file`: run the mappings and settings in a file.
    case sourceFile(path: String)
}

/// Where `:sp` and `:vs` put the new split.
enum IDEVimSplit: Equatable {
    case below, right
}

/// The tab `gt`, `:bn` and `:b` go to, among the active split's tabs.
enum IDEVimTabTarget: Equatable {
    case next, previous, first, last
    /// One-based, as `3gt` and `:b 3` count.
    case number(Int)
    /// The first tab whose file name contains the text.
    case named(String)
}

enum IDEVimPaneDirection: Equatable {
    case left, right, up, down, next, previous
}

/// What the engine asks its host to read back (`:ls`, paths relative to the project).
enum IDEVimHostQuery: Equatable {
    /// The project's folder, for `:e` with a relative path.
    case projectRoot
    /// The active split's tabs as `:ls` shows them.
    case tabList
    /// "1" while the completion popup shows, for `pumvisible()`.
    case completionVisible
}

enum IDEVimAction: Equatable {
    case move(IDEVimMotion)
    case operate(IDEVimOperator, IDEVimOperatorTarget)
    /// An operator on the visual selection. `linewise` forces whole lines (`X`, `Y`, `S` in
    /// visual mode).
    case visualOperate(IDEVimOperator, linewise: Bool)
    case selectObject(IDEVimTextObject)
    case paste(after: Bool, cursorAfter: Bool)
    case replaceCharacter(Character)
    case toggleCaseCharacter
    case join(spaces: Bool)
    case insert(IDEVimInsertKind)
    case replaceMode
    case visual(IDEVimVisualKind)
    case reselectVisual
    case swapVisualEnds(otherCorner: Bool)
    case blockInsert(append: Bool)
    case undo
    case redo
    case repeatLastChange
    case startRecording(Character)
    case stopRecording
    case playMacro(Character)
    case setMark(Character)
    case increment(Int)
    case scroll(IDEVimScroll)
    case commandLine(Character)
    /// An operator waiting for a search typed on the command line (`d/foo<CR>`).
    case operatorSearch(IDEVimOperator, forward: Bool)
    case repeatSubstitute
    /// `ds{char}`: removes the pair around the cursor.
    case deleteSurround(Character)
    /// `cs{old}{new}`: swaps the pair around the cursor for another.
    case changeSurround(Character, Character)
    /// `S{char}` in visual mode: puts the pair around the selection.
    case visualSurround(Character)
    /// `gn` / `gN`: selects the next (or previous) match of the last search.
    case selectSearchMatch(forward: Bool)
    /// `gf`: opens the file whose name is under the cursor (`file:12` goes to line 12).
    case goToFile
    case host(IDEVimHostAction)
    case escape
}

struct IDEVimCommand: Equatable {
    var register: Character?
    var count: Int?
    var action: IDEVimAction

    /// Whether `.` repeats this command.
    var isRepeatable: Bool {
        switch action {
        case .operate(let op, _): return op != .yank
        case .visualOperate(let op, _): return op != .yank
        case .paste, .replaceCharacter, .toggleCaseCharacter, .join, .insert, .replaceMode,
             .increment, .blockInsert, .deleteSurround, .changeSurround:
            return true
        default:
            return false
        }
    }
}

enum IDEVimParse: Equatable {
    case incomplete
    case invalid
    /// The keys don't belong to Vim (an unknown Control chord): let the editor have them.
    case passThrough
    case command(IDEVimCommand)
}

/// Turns the keys typed so far in normal or visual mode into a command. The engine keeps the
/// keys of an unfinished command and parses them again with each new key, so the parser has no
/// state of its own.
enum IDEVimParser {
    static let maxCount = 99_999

    static func parse(_ keys: [IDEVimKey], visual: Bool) -> IDEVimParse {
        var index = 0
        var register: Character?
        var count: Int?

        func readCount() {
            var value = 0
            var digits = 0
            while index < keys.count, let character = keys[index].character, character.isASCII, character.isNumber,
                  !(digits == 0 && character == "0") {
                value = min(maxCount, value * 10 + Int(String(character))!)
                digits += 1
                index += 1
            }
            if digits > 0 {
                count = min(maxCount, (count ?? 1) * value)
            }
        }

        // Counts and a register, in any order: `2"ayy`, `"a2yy`.
        while true {
            let before = index
            readCount()
            if index < keys.count, keys[index].character == "\"" {
                guard index + 1 < keys.count else { return .incomplete }
                guard let name = keys[index + 1].character, IDEVimRegisters.isValidName(name) else { return .invalid }
                register = name
                index += 2
            }
            if index == before { break }
        }
        guard index < keys.count else { return .incomplete }

        func command(_ action: IDEVimAction) -> IDEVimParse {
            .command(IDEVimCommand(register: register, count: count, action: action))
        }

        let rest = Array(keys[index...])
        let result = visual ? parseVisual(rest) : parseNormal(rest)
        switch result {
        case .needMore: return .incomplete
        case .invalid: return .invalid
        case .passThrough: return .passThrough
        case .action(let action, let extraCount):
            if let extraCount {
                count = min(maxCount, (count ?? 1) * extraCount)
            }
            return command(action)
        }
    }

    enum Step: Equatable {
        case needMore
        case invalid
        case passThrough
        case action(IDEVimAction, extraCount: Int?)
    }

    enum MotionStep: Equatable {
        case needMore
        case none
        case motion(IDEVimMotion, length: Int)
    }

    // MARK: - Motions

    /// A motion at the start of `keys`, with how many keys it took.
    static func motion(_ keys: [IDEVimKey]) -> MotionStep {
        guard let first = keys.first else { return .needMore }
        if let special = first.special {
            switch special {
            case .left, .backspace: return .motion(.left, length: 1)
            case .right: return .motion(.right, length: 1)
            case .up: return .motion(.up, length: 1)
            case .down: return .motion(.down, length: 1)
            case .home: return .motion(.lineStart, length: 1)
            case .end: return .motion(.lineEnd, length: 1)
            case .enter: return .motion(.nextLineFirstNonBlank, length: 1)
            default: return .none
            }
        }
        if first.control {
            switch first.text {
            case "n", "j": return .motion(.down, length: 1)
            case "p": return .motion(.up, length: 1)
            case "h": return .motion(.left, length: 1)
            case "m": return .motion(.nextLineFirstNonBlank, length: 1)
            default: return .none
            }
        }
        guard let key = first.character else { return .none }
        func withCharacter(_ make: (Character) -> IDEVimMotion) -> MotionStep {
            guard keys.count > 1 else { return .needMore }
            if keys[1].special == .enter { return .motion(make("\n"), length: 2) }
            if keys[1].special == .tab { return .motion(make("\t"), length: 2) }
            guard let character = keys[1].character else { return .none }
            return .motion(make(character), length: 2)
        }
        switch key {
        case "h": return .motion(.left, length: 1)
        case "l", " ": return .motion(.right, length: 1)
        case "j": return .motion(.down, length: 1)
        case "k": return .motion(.up, length: 1)
        case "w": return .motion(.wordForward(big: false), length: 1)
        case "W": return .motion(.wordForward(big: true), length: 1)
        case "b": return .motion(.wordBackward(big: false), length: 1)
        case "B": return .motion(.wordBackward(big: true), length: 1)
        case "e": return .motion(.wordEnd(big: false), length: 1)
        case "E": return .motion(.wordEnd(big: true), length: 1)
        case "0": return .motion(.lineStart, length: 1)
        case "^": return .motion(.firstNonBlank, length: 1)
        case "$": return .motion(.lineEnd, length: 1)
        case "|": return .motion(.column, length: 1)
        case "_": return .motion(.firstNonBlankDown, length: 1)
        case "+": return .motion(.nextLineFirstNonBlank, length: 1)
        case "-": return .motion(.previousLineFirstNonBlank, length: 1)
        case "G": return .motion(.documentEnd, length: 1)
        case "%": return .motion(.matchingPair, length: 1)
        case "}": return .motion(.paragraphForward, length: 1)
        case "{": return .motion(.paragraphBackward, length: 1)
        case "H": return .motion(.screenTop, length: 1)
        case "M": return .motion(.screenMiddle, length: 1)
        case "L": return .motion(.screenBottom, length: 1)
        case "n": return .motion(.searchNext(reversed: false), length: 1)
        case "N": return .motion(.searchNext(reversed: true), length: 1)
        case "*": return .motion(.searchWord(forward: true, whole: true), length: 1)
        case "#": return .motion(.searchWord(forward: false, whole: true), length: 1)
        case ";": return .motion(.repeatFind(reversed: false), length: 1)
        case ",": return .motion(.repeatFind(reversed: true), length: 1)
        case "f": return withCharacter { .findCharacter($0, forward: true, till: false) }
        case "F": return withCharacter { .findCharacter($0, forward: false, till: false) }
        case "t": return withCharacter { .findCharacter($0, forward: true, till: true) }
        case "T": return withCharacter { .findCharacter($0, forward: false, till: true) }
        case "'": return withCharacter { .mark($0, linewise: true) }
        case "`": return withCharacter { .mark($0, linewise: false) }
        case "g":
            guard keys.count > 1 else { return .needMore }
            switch keys[1].character {
            case "g": return .motion(.documentStart, length: 2)
            case "e": return .motion(.wordEndBackward(big: false), length: 2)
            case "E": return .motion(.wordEndBackward(big: true), length: 2)
            case "_": return .motion(.lastNonBlank, length: 2)
            case "j": return .motion(.down, length: 2)
            case "k": return .motion(.up, length: 2)
            case "0": return .motion(.lineStart, length: 2)
            case "^": return .motion(.firstNonBlank, length: 2)
            case "$": return .motion(.lineEnd, length: 2)
            case "*": return .motion(.searchWord(forward: true, whole: false), length: 2)
            case "#": return .motion(.searchWord(forward: false, whole: false), length: 2)
            default:
                if keys[1].special == .down { return .motion(.down, length: 2) }
                if keys[1].special == .up { return .motion(.up, length: 2) }
                return .none
            }
        default:
            return .none
        }
    }

    // MARK: - Normal mode

    /// `⌃W` and the key after it: moving between splits and making or closing them.
    static func windowCommand(_ keys: [IDEVimKey]) -> Step {
        guard keys.count > 1 else { return .needMore }
        guard keys.count == 2 else { return .invalid }
        let key = keys[1]
        if key.isEscape { return .action(.escape, extraCount: nil) }
        let action: IDEVimHostAction?
        switch key.special {
        case .left: action = .focusPane(.left)
        case .right: action = .focusPane(.right)
        case .up: action = .focusPane(.up)
        case .down: action = .focusPane(.down)
        case .some: action = nil
        case nil:
            // ⌃W ⌃H and the like do what ⌃W h does (a Control chord's text is lowercase).
            guard let character = key.text.first else { return .invalid }
            switch character {
            case "h": action = .focusPane(.left)
            case "j": action = .focusPane(.down)
            case "k": action = .focusPane(.up)
            case "l": action = .focusPane(.right)
            case "w": action = .focusPane(.next)
            case "W", "p": action = .focusPane(.previous)
            case "s", "S": action = .split(.below)
            case "v": action = .split(.right)
            case "n": action = .newFile(split: .below)
            case "c", "q": action = .closePane
            case "o": action = .onlyPane
            default: action = nil
            }
        }
        guard let action else { return .invalid }
        return .action(.host(action), extraCount: nil)
    }

    static func parseNormal(_ keys: [IDEVimKey]) -> Step {
        let first = keys[0]
        func act(_ action: IDEVimAction) -> Step { .action(action, extraCount: nil) }

        if first.isEscape { return act(.escape) }

        switch motion(keys) {
        case .needMore: return .needMore
        case .motion(let motion, let length):
            return length == keys.count ? act(.move(motion)) : .invalid
        case .none: break
        }

        if first.control {
            switch first.text {
            case "r": return act(.redo)
            case "a": return act(.increment(1))
            case "x": return act(.increment(-1))
            case "v", "q": return act(.visual(.block))
            case "e": return act(.scroll(.lines(1)))
            case "y": return act(.scroll(.lines(-1)))
            case "f": return act(.scroll(.pages(1)))
            case "b": return act(.scroll(.pages(-1)))
            case "d": return act(.scroll(.halfPage(down: true)))
            case "u": return act(.scroll(.halfPage(down: false)))
            case "o": return act(.host(.navigateBack))
            case "i": return act(.host(.navigateForward))
            case "]": return act(.host(.goToDefinition))
            case "w": return windowCommand(keys)
            default: return .passThrough
            }
        }
        if first.special == .tab { return act(.host(.navigateForward)) }
        if first.special == .delete { return act(.operate(.delete, .motion(.right))) }
        if first.special != nil { return .passThrough }
        guard let key = first.character else { return .invalid }

        func exactly(_ length: Int, _ action: IDEVimAction) -> Step {
            keys.count == length ? act(action) : .invalid
        }
        func withCharacter(_ make: (Character) -> IDEVimAction) -> Step {
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            if keys[1].isEscape { return act(.escape) }
            if keys[1].special == .enter { return act(make("\n")) }
            if keys[1].special == .tab { return act(make("\t")) }
            guard let character = keys[1].character else { return .invalid }
            return act(make(character))
        }

        switch key {
        case "d":
            if keys.count > 1, keys[1].character == "s" { return surroundTarget(keys, at: 2) { .deleteSurround($0) } }
            return operatorPending(.delete, keys: keys, keyLength: 1)
        case "c":
            if keys.count > 1, keys[1].character == "d" { return exactly(2, .host(.rename)) }
            if keys.count > 1, keys[1].character == "s" {
                guard keys.count > 2 else { return .needMore }
                if keys[2].isEscape { return act(.escape) }
                guard let old = keys[2].character else { return .invalid }
                return surroundTarget(keys, at: 3) { .changeSurround(old, $0) }
            }
            return operatorPending(.change, keys: keys, keyLength: 1)
        case "y":
            if keys.count > 1, keys[1].character == "s" { return surroundPending(keys) }
            return operatorPending(.yank, keys: keys, keyLength: 1)
        case ">": return operatorPending(.indent, keys: keys, keyLength: 1)
        case "<": return operatorPending(.outdent, keys: keys, keyLength: 1)
        case "=": return operatorPending(.reindent, keys: keys, keyLength: 1)
        case "x": return exactly(1, .operate(.delete, .motion(.right)))
        case "X": return exactly(1, .operate(.delete, .motion(.left)))
        case "D": return exactly(1, .operate(.delete, .motion(.lineEnd)))
        case "C": return exactly(1, .operate(.change, .motion(.lineEnd)))
        case "s": return exactly(1, .operate(.change, .motion(.right)))
        case "S": return exactly(1, .operate(.change, .lines))
        case "Y": return exactly(1, .operate(.yank, .motion(.lineEnd)))
        case "p": return exactly(1, .paste(after: true, cursorAfter: false))
        case "P": return exactly(1, .paste(after: false, cursorAfter: false))
        case "J": return exactly(1, .join(spaces: true))
        case "~": return exactly(1, .toggleCaseCharacter)
        case "r": return withCharacter { .replaceCharacter($0) }
        case "i": return exactly(1, .insert(.before))
        case "a": return exactly(1, .insert(.after))
        case "I": return exactly(1, .insert(.lineStart))
        case "A": return exactly(1, .insert(.lineEnd))
        case "o": return exactly(1, .insert(.lineBelow))
        case "O": return exactly(1, .insert(.lineAbove))
        case "R": return exactly(1, .replaceMode)
        case "v": return exactly(1, .visual(.character))
        case "V": return exactly(1, .visual(.line))
        case "u": return exactly(1, .undo)
        case ".": return exactly(1, .repeatLastChange)
        case "&": return exactly(1, .repeatSubstitute)
        case ":", "/", "?": return exactly(1, .commandLine(key))
        case "m": return withCharacter { .setMark($0) }
        case "q":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2, let name = keys[1].character, IDEVimRegisters.isRecordable(name) else { return .invalid }
            return act(.startRecording(name))
        case "@":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2, let name = keys[1].character,
                  name == "@" || name == ":" || IDEVimRegisters.isValidName(name) else { return .invalid }
            return act(.playMacro(name))
        case "g":
            guard keys.count > 1 else { return .needMore }
            switch keys[1].character {
            case "~": return operatorPending(.toggleCase, keys: keys, keyLength: 2)
            case "u": return operatorPending(.lowercase, keys: keys, keyLength: 2)
            case "U": return operatorPending(.uppercase, keys: keys, keyLength: 2)
            case "c": return operatorPending(.comment, keys: keys, keyLength: 2)
            case "J": return exactly(2, .join(spaces: false))
            case "p": return exactly(2, .paste(after: true, cursorAfter: true))
            case "P": return exactly(2, .paste(after: false, cursorAfter: true))
            case "v": return exactly(2, .reselectVisual)
            case "i": return exactly(2, .insert(.lastInsert))
            case "d": return exactly(2, .host(.goToDefinition))
            case "D": return exactly(2, .host(.goToDeclaration))
            case "y": return exactly(2, .host(.goToTypeDefinition))
            case "I": return exactly(2, .host(.goToImplementation))
            case "A", "r": return exactly(2, .host(.findUsages))
            case "h": return exactly(2, .host(.hover))
            case ".": return exactly(2, .host(.codeActions))
            case "t": return exactly(2, .host(.selectTab(.next)))
            case "T": return exactly(2, .host(.selectTab(.previous)))
            case "n": return exactly(2, .selectSearchMatch(forward: true))
            case "N": return exactly(2, .selectSearchMatch(forward: false))
            case "f", "F": return exactly(2, .goToFile)
            default: return .invalid
            }
        case "z":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            if keys[1].special == .enter { return act(.scroll(.cursorRow(.top, firstNonBlank: true))) }
            switch keys[1].character {
            case "t": return act(.scroll(.cursorRow(.top, firstNonBlank: false)))
            case "z": return act(.scroll(.cursorRow(.center, firstNonBlank: false)))
            case "b": return act(.scroll(.cursorRow(.bottom, firstNonBlank: false)))
            case ".": return act(.scroll(.cursorRow(.center, firstNonBlank: true)))
            case "-": return act(.scroll(.cursorRow(.bottom, firstNonBlank: true)))
            case "c": return act(.host(.fold))
            case "o": return act(.host(.unfold))
            case "a": return act(.host(.toggleFold))
            case "M": return act(.host(.foldAll))
            case "R": return act(.host(.unfoldAll))
            default: return .invalid
            }
        case "Z":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            switch keys[1].character {
            case "Z": return act(.host(.saveAndClose))
            case "Q": return act(.host(.close(force: true)))
            default: return .invalid
            }
        case "]", "[":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            let next = key == "]"
            switch keys[1].character {
            case "d": return act(.host(next ? .nextProblem : .previousProblem))
            case "c": return act(.host(next ? .nextChange : .previousChange))
            default: return .invalid
            }
        default:
            return .invalid
        }
    }

    /// Parses what follows an operator: a second count, then the operator again (whole lines), a
    /// text object or a motion.
    static func operatorPending(_ op: IDEVimOperator, keys: [IDEVimKey], keyLength: Int) -> Step {
        var index = keyLength
        var value = 0
        var digits = 0
        while index < keys.count, let character = keys[index].character, character.isASCII, character.isNumber,
              !(digits == 0 && character == "0") {
            value = min(maxCount, value * 10 + Int(String(character))!)
            digits += 1
            index += 1
        }
        let extra = digits > 0 ? value : nil
        guard index < keys.count else { return .needMore }
        if keys[index].isEscape { return .action(.escape, extraCount: nil) }
        let rest = Array(keys[index...])

        // The operator again: `dd`, `gUU`, `gUgU`, `g~~`.
        let typed = rest.compactMap(\.character).map(String.init).joined()
        let restIsPlain = rest.allSatisfy { $0.character != nil }
        if restIsPlain {
            for lineKey in op.lineKeys {
                if typed == lineKey { return .action(.operate(op, .lines), extraCount: extra) }
                if lineKey.hasPrefix(typed), typed.count < lineKey.count { return .needMore }
            }
        }

        if let character = rest[0].character, character == "/" || character == "?" {
            guard rest.count == 1 else { return .invalid }
            return .action(.operatorSearch(op, forward: character == "/"), extraCount: extra)
        }

        if let character = rest[0].character, character == "i" || character == "a" {
            guard rest.count > 1 else { return .needMore }
            guard rest.count == 2, let key = rest[1].character,
                  let object = IDEVimTextObject(key: key, inner: character == "i") else { return .invalid }
            return .action(.operate(op, .object(object)), extraCount: extra)
        }

        // `dgn`, `cgn`: the next match of the last search.
        if rest.count == 2, rest[0].character == "g", let character = rest[1].character, character == "n" || character == "N" {
            return .action(.operate(op, .searchMatch(forward: character == "n")), extraCount: extra)
        }

        switch motion(rest) {
        case .needMore: return .needMore
        case .none: return .invalid
        case .motion(let motion, let length):
            guard length == rest.count else { return .invalid }
            return .action(.operate(op, .motion(motion)), extraCount: extra)
        }
    }

    // MARK: - Surround

    /// `ys{motion}{char}` and `yss{char}`: the motion or text object is parsed as any operator's
    /// would be, then one more key names the pair.
    static func surroundPending(_ keys: [IDEVimKey]) -> Step {
        let placeholder = IDEVimOperator.surround(" ")
        guard keys.count > 2 else { return .needMore }
        if keys[keys.count - 1].isEscape { return .action(.escape, extraCount: nil) }
        switch operatorPending(placeholder, keys: keys, keyLength: 2) {
        case .needMore:
            return .needMore
        case .action(.operate, _):
            // The motion is complete; the pair's character comes next.
            return .needMore
        case .action(.escape, _):
            return .action(.escape, extraCount: nil)
        default:
            break
        }
        guard let character = keys[keys.count - 1].character,
              case .action(.operate(_, let target), let extra) = operatorPending(placeholder, keys: Array(keys.dropLast()), keyLength: 2) else {
            return .invalid
        }
        return .action(.operate(.surround(character), target), extraCount: extra)
    }

    /// The one character at `index` that names a pair (`ds"`, `cs'"`).
    static func surroundTarget(_ keys: [IDEVimKey], at index: Int, make: (Character) -> IDEVimAction) -> Step {
        guard keys.count > index else { return .needMore }
        guard keys.count == index + 1 else { return .invalid }
        if keys[index].isEscape { return .action(.escape, extraCount: nil) }
        guard let character = keys[index].character else { return .invalid }
        return .action(make(character), extraCount: nil)
    }

    // MARK: - Visual mode

    static func parseVisual(_ keys: [IDEVimKey]) -> Step {
        let first = keys[0]
        func act(_ action: IDEVimAction) -> Step { .action(action, extraCount: nil) }
        if first.isEscape { return act(.escape) }

        switch motion(keys) {
        case .needMore: return .needMore
        case .motion(let motion, let length):
            return length == keys.count ? act(.move(motion)) : .invalid
        case .none: break
        }

        if first.control {
            switch first.text {
            case "v", "q": return act(.visual(.block))
            case "e": return act(.scroll(.lines(1)))
            case "y": return act(.scroll(.lines(-1)))
            case "f": return act(.scroll(.pages(1)))
            case "b": return act(.scroll(.pages(-1)))
            case "d": return act(.scroll(.halfPage(down: true)))
            case "u": return act(.scroll(.halfPage(down: false)))
            case "a": return act(.increment(1))
            case "x": return act(.increment(-1))
            default: return .passThrough
            }
        }
        if first.special == .delete { return act(.visualOperate(.delete, linewise: false)) }
        if first.special != nil { return .passThrough }
        guard let key = first.character else { return .invalid }
        func exactly(_ length: Int, _ action: IDEVimAction) -> Step {
            keys.count == length ? act(action) : .invalid
        }

        switch key {
        case "d", "x": return exactly(1, .visualOperate(.delete, linewise: false))
        case "X", "D": return exactly(1, .visualOperate(.delete, linewise: true))
        case "c", "s": return exactly(1, .visualOperate(.change, linewise: false))
        case "C", "R": return exactly(1, .visualOperate(.change, linewise: true))
        case "S":
            // As in Zed and vim-surround: `S{char}` puts the pair around the selection.
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            if keys[1].isEscape { return act(.escape) }
            guard let character = keys[1].character else { return .invalid }
            return act(.visualSurround(character))
        case "y": return exactly(1, .visualOperate(.yank, linewise: false))
        case "Y": return exactly(1, .visualOperate(.yank, linewise: true))
        case ">": return exactly(1, .visualOperate(.indent, linewise: true))
        case "<": return exactly(1, .visualOperate(.outdent, linewise: true))
        case "=": return exactly(1, .visualOperate(.reindent, linewise: true))
        case "~": return exactly(1, .visualOperate(.toggleCase, linewise: false))
        case "u": return exactly(1, .visualOperate(.lowercase, linewise: false))
        case "U": return exactly(1, .visualOperate(.uppercase, linewise: false))
        case "J": return exactly(1, .join(spaces: true))
        case "p", "P": return exactly(1, .paste(after: key == "p", cursorAfter: false))
        case "o": return exactly(1, .swapVisualEnds(otherCorner: false))
        case "O": return exactly(1, .swapVisualEnds(otherCorner: true))
        case "I": return exactly(1, .blockInsert(append: false))
        case "A": return exactly(1, .blockInsert(append: true))
        case "v": return exactly(1, .visual(.character))
        case "V": return exactly(1, .visual(.line))
        case ":": return exactly(1, .commandLine(":"))
        case "/", "?": return exactly(1, .commandLine(key))
        case "r":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            if keys[1].isEscape { return act(.escape) }
            if keys[1].special == .enter { return act(.replaceCharacter("\n")) }
            guard let character = keys[1].character else { return .invalid }
            return act(.replaceCharacter(character))
        case "i", "a":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2, let objectKey = keys[1].character,
                  let object = IDEVimTextObject(key: objectKey, inner: key == "i") else { return .invalid }
            return act(.selectObject(object))
        case "g":
            guard keys.count > 1 else { return .needMore }
            switch keys[1].character {
            case "J": return exactly(2, .join(spaces: false))
            case "v": return exactly(2, .reselectVisual)
            case "c": return exactly(2, .visualOperate(.comment, linewise: true))
            case "n": return exactly(2, .selectSearchMatch(forward: true))
            case "N": return exactly(2, .selectSearchMatch(forward: false))
            case "~": return exactly(2, .visualOperate(.toggleCase, linewise: false))
            case "u": return exactly(2, .visualOperate(.lowercase, linewise: false))
            case "U": return exactly(2, .visualOperate(.uppercase, linewise: false))
            default: return .invalid
            }
        case "z":
            guard keys.count > 1 else { return .needMore }
            guard keys.count == 2 else { return .invalid }
            switch keys[1].character {
            case "t": return act(.scroll(.cursorRow(.top, firstNonBlank: false)))
            case "z": return act(.scroll(.cursorRow(.center, firstNonBlank: false)))
            case "b": return act(.scroll(.cursorRow(.bottom, firstNonBlank: false)))
            default: return .invalid
            }
        default:
            return .invalid
        }
    }
}
