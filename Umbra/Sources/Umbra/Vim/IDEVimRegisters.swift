import Foundation

/// The text in a register and how it was cut: by characters, whole lines, or a block (one string
/// per line of the block).
struct IDEVimRegister: Equatable {
    enum Kind: Equatable {
        case characterwise, linewise, blockwise
    }

    var text: String
    var kind: Kind

    /// For a block, its lines.
    var blockLines: [String] {
        text.components(separatedBy: "\n")
    }
}

/// Vim's registers. The unnamed register follows the system clipboard, as Zed's default
/// (`use_system_clipboard: always`) does: a yank or delete also copies, and `p` pastes what was
/// last copied anywhere.
@MainActor
final class IDEVimRegisters {
    /// Reads and writes the system clipboard; nil in tests that don't care.
    var clipboard: IDEVimClipboard?

    private var named: [Character: IDEVimRegister] = [:]
    private var numbered: [IDEVimRegister?] = Array(repeating: nil, count: 10)
    private var small: IDEVimRegister?
    private var unnamed: IDEVimRegister?
    /// What this engine last put on the clipboard, so a paste can tell whether it changed since.
    private var lastClipboardWrite: String?

    var lastInserted: String = ""
    var lastCommandLine: String = ""
    var lastSearch: String = ""

    nonisolated static func isValidName(_ name: Character) -> Bool {
        if name.isASCII, name.isLetter || name.isNumber { return true }
        return "\"-_+*.:/".contains(name)
    }

    nonisolated static func isRecordable(_ name: Character) -> Bool {
        name.isASCII && (name.isLetter || name.isNumber || name == "\"")
    }

    /// Text a yank stores: in the named register (or the clipboard), else in `"` and `"0`.
    func storeYank(_ register: IDEVimRegister, into name: Character?) {
        guard let name, name != "\"" else {
            numbered[0] = register
            setUnnamed(register)
            return
        }
        store(register, named: name)
    }

    /// Text a delete or change stores. Without a name, a delete of whole lines or across lines
    /// shifts `"1`…`"9`, a smaller one goes to `"-`; `"` gets it either way.
    func storeDelete(_ register: IDEVimRegister, into name: Character?, forceNumbered: Bool = false) {
        if name == "_" { return }
        if let name, name != "\"" {
            store(register, named: name)
            return
        }
        if register.kind != .characterwise || register.text.contains("\n") || forceNumbered {
            numbered.removeLast()
            numbered.insert(nil, at: 1)
            numbered[1] = register
        } else {
            small = register
        }
        setUnnamed(register)
    }

    private func store(_ register: IDEVimRegister, named name: Character) {
        switch name {
        case "_":
            return
        case "+", "*":
            writeClipboard(register)
            unnamed = register
        case "-":
            small = register
            setUnnamed(register)
        default:
            if name.isASCII, name.isNumber, let index = Int(String(name)) {
                numbered[index] = register
                setUnnamed(register)
            } else if name.isUppercase {
                let lower = Character(name.lowercased())
                if var existing = named[lower] {
                    if existing.kind == .linewise || register.kind == .linewise {
                        let head = existing.text.hasSuffix("\n") || existing.text.isEmpty ? existing.text : existing.text + "\n"
                        existing.text = head + register.text
                        existing.kind = .linewise
                        if !existing.text.hasSuffix("\n") { existing.text += "\n" }
                    } else {
                        existing.text += register.text
                    }
                    named[lower] = existing
                    setUnnamed(existing)
                } else {
                    named[lower] = register
                    setUnnamed(register)
                }
            } else {
                named[name] = register
                setUnnamed(register)
            }
        }
    }

    private func setUnnamed(_ register: IDEVimRegister) {
        unnamed = register
        writeClipboard(register)
    }

    private func writeClipboard(_ register: IDEVimRegister) {
        guard let clipboard else { return }
        clipboard.write(register.text)
        lastClipboardWrite = register.text
    }

    /// Sets a named register's text directly (macros recorded with `q`).
    func setMacro(_ text: String, named name: Character) {
        let register = IDEVimRegister(text: text, kind: .characterwise)
        if name.isUppercase, let existing = named[Character(name.lowercased())] {
            named[Character(name.lowercased())] = IDEVimRegister(text: existing.text + text, kind: existing.kind)
        } else if name == "\"" {
            unnamed = register
        } else if name.isASCII, name.isNumber, let index = Int(String(name)) {
            numbered[index] = register
        } else {
            named[Character(name.lowercased())] = register
        }
    }

    /// The register to paste or replay. The unnamed one gives way to the clipboard when something
    /// else was copied since this engine last wrote it.
    func read(_ name: Character?) -> IDEVimRegister? {
        switch name ?? "\"" {
        case "\"":
            if let clipboard, let text = clipboard.read(), text != lastClipboardWrite {
                return IDEVimRegister(text: text, kind: text.hasSuffix("\n") ? .linewise : .characterwise)
            }
            return unnamed
        case "+", "*":
            guard let text = clipboard?.read() else { return unnamed }
            if text == lastClipboardWrite, let unnamed { return unnamed }
            return IDEVimRegister(text: text, kind: text.hasSuffix("\n") ? .linewise : .characterwise)
        case "-": return small
        case "_": return nil
        case ".": return IDEVimRegister(text: lastInserted, kind: .characterwise)
        case ":": return IDEVimRegister(text: lastCommandLine, kind: .characterwise)
        case "/": return IDEVimRegister(text: lastSearch, kind: .characterwise)
        case let name where name.isASCII && name.isNumber:
            return numbered[Int(String(name))!]
        case let name:
            return named[Character(name.lowercased())]
        }
    }
}

/// The system clipboard as Vim mode needs it.
@MainActor
protocol IDEVimClipboard: AnyObject {
    func read() -> String?
    func write(_ text: String)
}
