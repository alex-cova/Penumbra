import Foundation

/// Key mappings (`:nmap`, `:inoremap`…): keys pass through here before the engine reads them.
/// A key that starts a mapping is held until the mapping is complete, another key shows it
/// can't be, or `timeoutlen` runs out (the host calls `mapTimeoutElapsed(generation:)`).
extension IDEVimEngine {
    static let maxMapDepth = 200

    /// The mapping table that applies to the next key, or nil when the next key goes on a
    /// command already started (`gx`, `fx`, `ra`, `"a`, `diw`), which Vim doesn't map.
    func mappableMode() -> IDEVimMapMode? {
        if awaitingInsertRegister || awaitingCommandLineRegister { return nil }
        if commandLine != nil { return .commandLine }
        switch mode {
        case .insert, .replace:
            return .insert
        case .visual:
            return Self.commandStarted(pendingKeys) == nil ? .visual : nil
        case .normal:
            switch Self.commandStarted(pendingKeys) {
            case nil: return .normal
            case .some(let keys): return Self.isOperator(keys) ? .operatorPending : nil
            }
        }
    }

    /// The keys of an unfinished command after its counts and register (`"a2d3` gives `d3`),
    /// or nil when only counts and a register have been typed.
    static func commandStarted(_ keys: [IDEVimKey]) -> ArraySlice<IDEVimKey>? {
        var index = 0
        while index < keys.count {
            if keys[index].character == "\"" {
                guard index + 1 < keys.count else { return keys[index...] }
                index += 2
            } else if keys[index].isDigit, keys[index].character != "0" || index > 0 && keys[index - 1].isDigit {
                index += 1
            } else {
                break
            }
        }
        return index < keys.count ? keys[index...] : nil
    }

    /// An operator, maybe with a count after it, waiting for its motion: `d`, `c2`, `g~`, `>`.
    static func isOperator(_ keys: ArraySlice<IDEVimKey>) -> Bool {
        guard let first = keys.first?.character else { return false }
        var rest = keys.dropFirst()
        if "dcy<>=!".contains(first) {
            // `dd`, `cc` are whole commands, not an operator waiting.
        } else if first == "g", let second = rest.first?.character, "~uU?qw".contains(second) {
            rest = rest.dropFirst()
        } else {
            return false
        }
        return rest.allSatisfy { $0.isDigit }
    }

    /// Whether `key`, a key Vim only knows from mappings (⌘, ⌥, function keys), is mapped in
    /// the current mode after the keys held so far. The host leaves every other such key to
    /// the menus and the editor.
    func mapsChord(_ key: IDEVimKey) -> Bool {
        guard mappingSuppressed == 0, let mapMode = mappableMode() else { return false }
        return configuration.hasMapping(startingWith: mapBuffer + [key], in: mapMode)
    }

    /// One key through the mappings. Returns what `handle(_:)` returns: false when the editor
    /// should have the key (it is then typed here instead when `typeIfUnhandled`).
    func mapAndDispatch(_ key: IDEVimKey, typeIfUnhandled: Bool) -> Bool {
        if mapBuffer.isEmpty {
            guard mappingSuppressed == 0, let mapMode = mappableMode(), !configuration.isEmpty(mapMode) else {
                return dispatchKey(key, type: typeIfUnhandled)
            }
        }
        mapBuffer.append(key)
        return settleMapBuffer(timedOut: false, typeLast: typeIfUnhandled)
    }

    /// Runs what the held keys come to: a mapping, the keys themselves, or nothing yet while a
    /// longer mapping may still match.
    func settleMapBuffer(timedOut: Bool, typeLast: Bool) -> Bool {
        guard !mapBuffer.isEmpty else { return true }
        let keys = mapBuffer
        let mapMode = mappingSuppressed == 0 ? mappableMode() : nil
        var lookup: (exact: IDEVimConfiguration.Mapping?, longer: Bool) = (nil, false)
        if let mapMode { lookup = configuration.lookup(keys, in: mapMode) }
        // Only typed keys wait for more: keys from a mapping's right side, a macro or `:normal`
        // take the mapping they make now.
        if lookup.longer, !timedOut, mapDepth == 0, replayDepth == 0 {
            requestMapTimeout()
            return true
        }
        mapBuffer = []
        var matched = lookup.exact
        if matched == nil, let mapMode {
            // A longer mapping didn't come of it: the longest mapping the keys start with.
            for length in stride(from: keys.count - 1, through: 1, by: -1) {
                if let shorter = configuration.lookup(Array(keys.prefix(length)), in: mapMode).exact {
                    matched = shorter
                    break
                }
            }
        }
        let rest: ArraySlice<IDEVimKey>
        var handled: Bool
        if let matched {
            rest = keys.dropFirst(matched.lhs.count)
            runMapping(matched)
            handled = true
        } else {
            rest = keys.dropFirst()
            handled = dispatchKey(keys[0], type: rest.isEmpty ? typeLast : true)
        }
        for (index, key) in rest.enumerated() {
            handled = mapAndDispatch(key, typeIfUnhandled: index == rest.count - 1 ? typeLast : true)
        }
        return handled
    }

    /// Feeds a mapping's right side. With `noremap` its keys are not mapped again; otherwise
    /// they are, except a right side that starts with the left side doesn't map that part again
    /// (`nmap x xp` would otherwise never end).
    private func runMapping(_ mapping: IDEVimConfiguration.Mapping) {
        guard mapDepth < Self.maxMapDepth else {
            message = "Recursive mapping"
            return
        }
        mapDepth += 1
        defer { mapDepth -= 1 }
        var mapping = mapping
        if let expression = mapping.expression {
            do {
                mapping.rhs = try IDEVimExpression.evaluate(expression, context: expressionContext()).keys
            } catch let failure as IDEVimExpression.Failure {
                message = failure.message
                return
            } catch {
                return
            }
        }
        var keys = mapping.rhs[...]
        if !mapping.noremap, mapping.rhs.starts(with: mapping.lhs) {
            for key in mapping.lhs { _ = dispatchKey(key, type: true) }
            keys = keys.dropFirst(mapping.lhs.count)
        }
        for key in keys {
            if mapping.noremap {
                _ = dispatchKey(key, type: true)
            } else {
                _ = mapAndDispatch(key, typeIfUnhandled: true)
            }
        }
    }

    /// What an `<expr>` mapping's expression reads: the count and register typed before the
    /// mapped key, the mode, the cursor and the lines.
    func expressionContext() -> IDEVimExpression.Context {
        var context = IDEVimExpression.Context()
        var count = 0
        var register: Character = "\""
        var digits = ""
        var index = 0
        let keys = pendingKeys
        while index < keys.count {
            if keys[index].character == "\"", index + 1 < keys.count, let name = keys[index + 1].character {
                register = name
                index += 2
                continue
            }
            if keys[index].isDigit {
                digits.append(keys[index].text)
            } else if !digits.isEmpty {
                count = max(1, count) * (Int(digits) ?? 1)
                digits = ""
            }
            index += 1
        }
        if !digits.isEmpty { count = max(1, count) * (Int(digits) ?? 1) }
        context.count = min(count, Self.maxCount)
        context.register = register
        let modeKeys: [IDEVimKey]
        if commandLine != nil {
            modeKeys = [.char("c")]
        } else {
            switch mode {
            case .normal: modeKeys = mappableMode() == .operatorPending ? [.char("n"), .char("o")] : [.char("n")]
            case .insert: modeKeys = [.char("i")]
            case .replace: modeKeys = [.char("R")]
            case .visual(.character): modeKeys = [.char("v")]
            case .visual(.line): modeKeys = [.char("V")]
            case .visual(.block): modeKeys = [.ctrl("v")]
            }
        }
        context.mode = modeKeys
        let caret = mode.isVisual ? visualHead : buffer.cursor
        let row = buffer.row(at: caret)
        context.line = row + 1
        context.column = caret - buffer.lineStart(row) + 1
        context.lineCount = buffer.lineCount
        let buffer = self.buffer
        context.lineText = { line in buffer.lineText(line - 1) }
        context.completionVisible = hostQuery?(.completionVisible) == "1"
        context.searchForward = lastSearch?.forward ?? true
        context.ignoreCase = configuration.ignoreCase
        context.smartCase = configuration.smartCase
        context.leader = configuration.leader
        let registers = self.registers
        context.registerText = { name in registers.read(name)?.text }
        return context
    }

    private func requestMapTimeout() {
        mapTimeoutGeneration += 1
        guard configuration.timeoutEnabled else { return }
        onMapTimeoutRequest?(configuration.timeoutLength, mapTimeoutGeneration)
    }

    /// `timeoutlen` ran out for the keys held when `generation` was handed out: run them.
    func mapTimeoutElapsed(generation: Int) {
        guard generation == mapTimeoutGeneration, !mapBuffer.isEmpty else { return }
        _ = settleMapBuffer(timedOut: true, typeLast: true)
        notify()
    }

    /// Runs the held keys now, as if `timeoutlen` had run out.
    func flushPendingMapping() {
        mapTimeoutElapsed(generation: mapTimeoutGeneration)
    }

    /// `:map` and its family, `:let`, and `:source`. Returns false for any other command.
    func runMapCommand(_ name: String, bang: Bool, arguments: String) -> Bool {
        if name == "so" || name == "sou" || name == "sour" || name == "sourc" || name == "source" {
            guard !arguments.isEmpty else {
                message = "Argument required"
                return true
            }
            guard let path = Self.expandPath(
                arguments, currentFile: buffer.documentPath, projectRoot: hostQuery?(.projectRoot),
                home: FileManager.default.homeDirectoryForCurrentUser.path
            ) else {
                message = "No file name to expand % in"
                return true
            }
            if performHostAction?(.sourceFile(path: path)) != true {
                message = "Not available here"
            }
            return true
        }
        guard let result = configuration.run(name: name, bang: bang, arguments: arguments) else { return false }
        if !result.isEmpty { message = result }
        return true
    }
}
