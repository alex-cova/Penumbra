import AppKit
import Penumbra
import SwiftUI

/// Menu items whose shortcut depends on the selected ``KeymapPreset``.
///
/// SwiftUI menu key equivalents are handled before the editor sees a key, so a shortcut written
/// on a menu item shadows the preset's `Keymap` binding for the same keys. Every command whose
/// key differs between presets goes through ``IDEMenuShortcuts`` instead of a literal
/// `.keyboardShortcut`. Editor-level actions (duplicate line, toggle comment, …) are not listed:
/// they live in `Keymap` and are dispatched by the text view.
enum IDEMenuCommand: CaseIterable, Hashable {
    /// `menu.find`, the name `keybindings.json` uses for this item.
    var bindingID: String { "menu.\(self)" }

    static func command(bindingID: String) -> IDEMenuCommand? {
        allCases.first { $0.bindingID == bindingID }
    }
    // File
    case newFile, openFile, openFolder, save, saveAll, saveAs, reloadAllFromDisk, closeTab
    // Edit
    case find, replace, findInFiles, replaceInFiles, copyPathReference
    // Go
    case goToFile, goToSymbol, fileStructure, goToLine, recentLocations, commandPalette, nextProblem, previousProblem
    case navigateBack, navigateForward
    case toggleBookmark, toggleBookmarkWithMnemonic, showBookmarks, nextBookmark, previousBookmark
    // Java
    case showContextActions, parameterInfo, goToTypeDefinition
    case inspectCode, runInspectionByName
    case extractVariable, extractField, extractConstant, extractMethod
    case inlineVariable, encapsulateField
    case runLastConfiguration, debugLastConfiguration, runInContext, debugInContext
    // Git
    case gitPull, gitPush, gitFileHistory, gitRevert
    // Run
    case toggleBreakpoint, debugResume, debugPause, debugStepOver, debugStepInto, debugStepOut, debugStop
    case evaluateExpression, quickEvaluate
    case viewBreakpoints, muteBreakpoints, debugRunToCursor, debugForceRunToCursor, debugForceStepInto
    case debugSmartStepInto, debugDropFrame, debugForceReturn, showExecutionPoint, traceStream
    // HTTP
    case sendHTTPRequest
    // Database
    case executeDatabaseStatement, executeAllDatabaseStatements, cancelDatabaseStatement
    // Agent
    case runMarkdownWithAgent, newAgentChat, nextAgentChat, previousAgentChat
    // View
    case splitRight, splitDown
    case toggleSidebar, toggleStructure, revealActiveFile, markdownPreview
    case toggleTerminal, toggleProblems, toggleSourceControl
    case recentChanges
    case newTerminalTab, nextTerminalTab, previousTerminalTab
    case splitTerminalRight, splitTerminalDown, zoomTerminalPane
    case focusTerminalLeft, focusTerminalRight, focusTerminalUp, focusTerminalDown
    case nextTab, previousTab, nextSplit, previousSplit
    case toggleDebugTool, hideAllToolWindows
    case zoomIn, zoomOut, resetZoom
    // Window modes
    case aiMode, terminalMode, gitWorkspace
}

/// The menu shortcut of each ``IDEMenuCommand`` under each ``KeymapPreset``.
///
/// The Sublime and Default columns are the shortcuts Umbra has always shipped. The IntelliJ
/// column starts from the same table and applies IntelliJ IDEA's macOS keys where they differ;
/// a `nil` entry there removes a shortcut that would clash with an IntelliJ binding.
enum IDEMenuShortcuts {
// swiftlint:disable:previous type_body_length
    static func shortcut(
        for command: IDEMenuCommand,
        in preset: KeymapPreset,
        goToFile: GoToFileShortcut? = nil,
        fileRevision: Int = 0
    ) -> KeyboardShortcut? {
        _ = fileRevision
        if let override = IDEKeybindingFile.menuOverride(for: command) {
            if override.isEmpty { return nil }
            guard let stroke = KeyStroke(binding: override), !stroke.isChorded else { return nil }
            return keyboardShortcut(for: stroke.chords[0])
        }
        if command == .goToFile, goToFile == .doubleShift {
            return nil
        }
        if command == .goToFile, let custom = goToFile?.menuShortcut {
            return custom
        }
        let presetShortcut: KeyboardShortcut? = {
            switch preset {
            case .sublime, .default_:
                return base[command] ?? nil
            case .intelliJ:
                if let override = intelliJOverrides[command] {
                    return override
                }
                return base[command] ?? nil
            case .vsCode:
                if let override = vsCodeOverrides[command] {
                    return override
                }
                return base[command] ?? nil
            }
        }()
        // The Go to File override takes its key from whatever held it: Open Folder in the
        // Sublime column, Parameter Info in IntelliJ's.
        if goToFile?.menuShortcut != nil, presetShortcut == goToFile?.menuShortcut {
            return nil
        }
        // So does a binding in `keybindings.json`: menus run before the editor, so a menu item
        // that kept the key would leave the user's binding dead.
        if let presetShortcut, IDEKeybindingFile.claimedMenuShortcuts.contains(presetShortcut) {
            return nil
        }
        return presetShortcut
    }

    /// Keys `KeyChord` matches by hardware code: the name `keybindings.json` uses and the menu key equivalent.
    private struct HardwareKey {
        let name: String
        let code: UInt16
        let key: KeyEquivalent
        var isFunctionKey = false
    }

    private static let hardwareKeys: [HardwareKey] = {
        var keys = [
            HardwareKey(name: "space", code: 0x31, key: .space),
            HardwareKey(name: "return", code: 0x24, key: .return),
            HardwareKey(name: "tab", code: 0x30, key: .tab),
            HardwareKey(name: "escape", code: 0x35, key: .escape),
            HardwareKey(name: "delete", code: 0x33, key: .delete),
            HardwareKey(name: "forwarddelete", code: 0x75, key: .deleteForward),
            HardwareKey(name: "up", code: 0x7E, key: .upArrow),
            HardwareKey(name: "down", code: 0x7D, key: .downArrow),
            HardwareKey(name: "left", code: 0x7B, key: .leftArrow),
            HardwareKey(name: "right", code: 0x7C, key: .rightArrow),
            HardwareKey(name: "home", code: 0x73, key: .home),
            HardwareKey(name: "end", code: 0x77, key: .end),
            HardwareKey(name: "pageup", code: 0x74, key: .pageUp),
            HardwareKey(name: "pagedown", code: 0x79, key: .pageDown)
        ]
        let functionKeyCodes: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]
        for (index, code) in functionKeyCodes.enumerated() {
            let key = functionKey(NSF1FunctionKey + index, name: "F\(index + 1)")
            keys.append(HardwareKey(name: "f\(index + 1)", code: code, key: key, isFunctionKey: true))
        }
        return keys
    }()

    /// A single chord as a menu shortcut. Return, Tab, the arrows and the like need ⌘, ⌃ or ⌥: a
    /// menu item on the bare key would take it from every text field in the app. Function keys do not.
    static func keyboardShortcut(for chord: KeyChord) -> KeyboardShortcut? {
        var modifiers: EventModifiers = []
        if chord.modifiers.contains(.command) { modifiers.insert(.command) }
        if chord.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if chord.modifiers.contains(.option) { modifiers.insert(.option) }
        if chord.modifiers.contains(.control) { modifiers.insert(.control) }
        switch chord.key {
        case .character(let text):
            guard let character = text.first else {
                return nil
            }
            return KeyboardShortcut(KeyEquivalent(character), modifiers: modifiers)
        case .code(let code):
            guard let hardware = hardwareKeys.first(where: { $0.code == code }) else {
                return nil
            }
            guard hardware.isFunctionKey || !chord.modifiers.isDisjoint(with: [.command, .control, .option]) else {
                return nil
            }
            return KeyboardShortcut(hardware.key, modifiers: modifiers)
        }
    }

    /// `cmd+shift+y`, in the same words `keybindings.json` accepts. Empty when the item has no shortcut.
    static func bindingString(of shortcut: KeyboardShortcut?) -> String {
        guard let shortcut else { return "" }
        var parts: [String] = []
        if shortcut.modifiers.contains(.command) { parts.append("cmd") }
        if shortcut.modifiers.contains(.shift) { parts.append("shift") }
        if shortcut.modifiers.contains(.option) { parts.append("opt") }
        if shortcut.modifiers.contains(.control) { parts.append("ctrl") }
        parts.append(hardwareKeys.first { $0.key.character == shortcut.key.character }?.name
            ?? String(shortcut.key.character).lowercased())
        return parts.joined(separator: "+")
    }

    private static func functionKey(_ code: Int, name: String) -> KeyEquivalent {
        guard let scalar = UnicodeScalar(code) else { fatalError("\(name) function key is not a valid scalar") }
        return KeyEquivalent(Character(scalar))
    }

    private static let functionKey12 = functionKey(NSF12FunctionKey, name: "F12")
    private static let functionKey1 = functionKey(NSF1FunctionKey, name: "F1")
    private static let functionKey2 = functionKey(NSF2FunctionKey, name: "F2")
    private static let functionKey7 = functionKey(NSF7FunctionKey, name: "F7")
    private static let functionKey8 = functionKey(NSF8FunctionKey, name: "F8")
    private static let functionKey3 = functionKey(NSF3FunctionKey, name: "F3")
    private static let functionKey9 = functionKey(NSF9FunctionKey, name: "F9")
    private static let functionKey10 = functionKey(NSF10FunctionKey, name: "F10")

    private static let base: [IDEMenuCommand: KeyboardShortcut?] = [
        .newFile: KeyboardShortcut("n"),
        .openFile: KeyboardShortcut("o"),
        .openFolder: KeyboardShortcut("o", modifiers: [.command, .shift]),
        .save: KeyboardShortcut("s"),
        .saveAll: KeyboardShortcut("s", modifiers: [.command, .option]),
        .reloadAllFromDisk: nil,
        .saveAs: KeyboardShortcut("s", modifiers: [.command, .shift]),
        .closeTab: KeyboardShortcut("w"),
        .find: KeyboardShortcut("f"),
        .replace: KeyboardShortcut("f", modifiers: [.command, .option]),
        .findInFiles: KeyboardShortcut("f", modifiers: [.command, .shift]),
        .goToFile: KeyboardShortcut("p"),
        .goToSymbol: KeyboardShortcut("r"),
        .goToLine: KeyboardShortcut("l"),
        .commandPalette: KeyboardShortcut("p", modifiers: [.command, .shift]),
        .showContextActions: KeyboardShortcut(.return, modifiers: .option),
        .parameterInfo: nil,
        .inspectCode: nil,
        // IntelliJ's macOS key for Run Inspection by Name, in every preset.
        .runInspectionByName: KeyboardShortcut("i", modifiers: [.command, .option, .shift]),
        .replaceInFiles: nil,
        // IntelliJ's Copy Reference key, in every preset.
        .copyPathReference: KeyboardShortcut("c", modifiers: [.command, .option, .shift]),
        .gitPull: nil,
        .gitPush: nil,
        .gitFileHistory: nil,
        .gitRevert: nil,
        .nextSplit: nil,
        .previousSplit: nil,
        .toggleDebugTool: nil,
        .hideAllToolWindows: nil,
        .resetZoom: nil,
        // F3 in Sublime and Default; IntelliJ gives F3 to bookmarks and moves this to ⌘F8.
        .toggleBreakpoint: KeyboardShortcut(functionKey3, modifiers: []),
        // Sublime Text's bookmark keys: ⌘F2 toggles, F2 / ⇧F2 step, ⇧⌘F2 lists.
        .toggleBookmark: KeyboardShortcut(functionKey2, modifiers: .command),
        .toggleBookmarkWithMnemonic: nil,
        .showBookmarks: KeyboardShortcut(functionKey2, modifiers: [.command, .shift]),
        .nextBookmark: KeyboardShortcut(functionKey2, modifiers: []),
        .previousBookmark: KeyboardShortcut(functionKey2, modifiers: .shift),
        // Back and Forward are ⌘[ and ⌘] in every preset's `Keymap` too.
        .navigateBack: KeyboardShortcut("[", modifiers: .command),
        .navigateForward: KeyboardShortcut("]", modifiers: .command),
        .viewBreakpoints: nil,
        .muteBreakpoints: nil,
        .debugRunToCursor: nil,
        .debugForceRunToCursor: nil,
        .debugForceStepInto: nil,
        .debugSmartStepInto: nil,
        .debugDropFrame: nil,
        .debugForceReturn: nil,
        .showExecutionPoint: nil,
        .traceStream: nil,
        .debugResume: nil,
        .debugPause: nil,
        .debugStepOver: nil,
        .debugStepInto: nil,
        .debugStepOut: nil,
        .debugStop: nil,
        .evaluateExpression: nil,
        .quickEvaluate: nil,
        .runInContext: nil,
        .debugInContext: nil,
        .fileStructure: KeyboardShortcut(functionKey12, modifiers: .command),
        .nextProblem: nil,
        .previousProblem: nil,
        .goToTypeDefinition: nil,
        .extractVariable: KeyboardShortcut("v", modifiers: [.command, .option]),
        .extractField: KeyboardShortcut("f", modifiers: [.command, .option, .shift]),
        .extractConstant: KeyboardShortcut("c", modifiers: [.command, .option]),
        .extractMethod: KeyboardShortcut("m", modifiers: [.command, .option]),
        .inlineVariable: KeyboardShortcut("n", modifiers: [.command, .option]),
        .encapsulateField: KeyboardShortcut("e", modifiers: [.command, .option]),
        .runLastConfiguration: KeyboardShortcut("r", modifiers: [.control, .option]),
        .debugLastConfiguration: KeyboardShortcut("d", modifiers: [.control, .option]),
        .sendHTTPRequest: KeyboardShortcut("r", modifiers: [.command, .shift]),
        // ⌘↩ and ⇧⌘↩ are editor actions in several presets.
        .executeDatabaseStatement: KeyboardShortcut(.return, modifiers: [.control, .shift]),
        .executeAllDatabaseStatements: KeyboardShortcut(.return, modifiers: [.control, .shift, .command]),
        // ⌘. is Show Context Actions in one preset, so the database's Cancel uses ⌃⌘. everywhere.
        .cancelDatabaseStatement: KeyboardShortcut(".", modifiers: [.control, .command]),
        // ⌃⌘↩ is bound by no preset's `Keymap`, so one key serves all of them.
        .runMarkdownWithAgent: KeyboardShortcut(.return, modifiers: [.control, .command]),
        .newAgentChat: KeyboardShortcut("t", modifiers: [.command, .option]),
        // ⌥⌘[ and ⌥⌘] fold and unfold, or move by code block in IntelliJ.
        .nextAgentChat: KeyboardShortcut("]", modifiers: [.control, .command]),
        .previousAgentChat: KeyboardShortcut("[", modifiers: [.control, .command]),
        .aiMode: KeyboardShortcut("i", modifiers: [.control, .command]),
        .terminalMode: KeyboardShortcut("t", modifiers: [.control, .command]),
        // ⌃⌘G is Toggle Changes.
        .gitWorkspace: KeyboardShortcut("v", modifiers: [.control, .command]),
        .splitRight: KeyboardShortcut("\\", modifiers: .command),
        .splitDown: KeyboardShortcut("\\", modifiers: [.command, .shift]),
        .toggleSidebar: KeyboardShortcut("0", modifiers: .command),
        .toggleStructure: KeyboardShortcut("7", modifiers: .command),
        // ⌥⌘E is Encapsulate Field (Java menu); two items cannot share it, so Reveal has no key.
        .revealActiveFile: nil,
        .markdownPreview: KeyboardShortcut("b", modifiers: .command),
        .toggleTerminal: KeyboardShortcut("`", modifiers: .control),
        .toggleProblems: KeyboardShortcut("m", modifiers: [.command, .shift]),
        .toggleSourceControl: KeyboardShortcut("g", modifiers: [.command, .control]),
        .newTerminalTab: KeyboardShortcut("`", modifiers: [.control, .shift]),
        // macOS's standard tab switching, and the usual editor zoom keys.
        .nextTab: KeyboardShortcut("]", modifiers: [.command, .shift]),
        .previousTab: KeyboardShortcut("[", modifiers: [.command, .shift]),
        .zoomIn: KeyboardShortcut("=", modifiers: .command),
        .zoomOut: KeyboardShortcut("-", modifiers: .command),
        .nextTerminalTab: KeyboardShortcut(.rightArrow, modifiers: [.control, .option]),
        .previousTerminalTab: KeyboardShortcut(.leftArrow, modifiers: [.control, .option]),
        // Terminal panes: ⌃⌥ with the editor's split key, ⌃⌥⌘ and the arrows to move between panes.
        .splitTerminalRight: KeyboardShortcut("\\", modifiers: [.control, .option]),
        .splitTerminalDown: KeyboardShortcut("\\", modifiers: [.control, .option, .shift]),
        .zoomTerminalPane: KeyboardShortcut(.return, modifiers: [.control, .option]),
        .focusTerminalLeft: KeyboardShortcut(.leftArrow, modifiers: [.control, .option, .command]),
        .focusTerminalRight: KeyboardShortcut(.rightArrow, modifiers: [.control, .option, .command]),
        .focusTerminalUp: KeyboardShortcut(.upArrow, modifiers: [.control, .option, .command]),
        .focusTerminalDown: KeyboardShortcut(.downArrow, modifiers: [.control, .option, .command])
    ]

    /// Visual Studio Code's macOS keys where they differ from the shared column: ⌘T Go to Symbol,
    /// ⌃G Go to Line, ⇧⌘O the file outline (so Open Folder, which VS Code puts on ⌘K ⌘O, has no
    /// key), ⌃- / ⌃⇧- Back and Forward (⌘[ and ⌘] indent), ⌘B the sidebar (so the Markdown preview
    /// takes ⇧⌘V), ⌘. quick fixes, ⇧⌘Space parameter hints and F8 / ⇧F8 for problems. These also
    /// free the keys the ⌘K fold chords end in (⌘0, ⌘[, ⌘]).
    private static let vsCodeOverrides: [IDEMenuCommand: KeyboardShortcut?] = [
        .goToSymbol: KeyboardShortcut("t"),
        .goToLine: KeyboardShortcut("g", modifiers: .control),
        .openFolder: nil,
        .fileStructure: KeyboardShortcut("o", modifiers: [.command, .shift]),
        .navigateBack: KeyboardShortcut("-", modifiers: .control),
        .navigateForward: KeyboardShortcut("-", modifiers: [.control, .shift]),
        .toggleSidebar: KeyboardShortcut("b"),
        .markdownPreview: KeyboardShortcut("v", modifiers: [.command, .shift]),
        .showContextActions: KeyboardShortcut(".", modifiers: .command),
        .parameterInfo: KeyboardShortcut(.space, modifiers: [.command, .shift]),
        .nextProblem: KeyboardShortcut(functionKey8, modifiers: []),
        .previousProblem: KeyboardShortcut(functionKey8, modifiers: .shift),
        // F2 is Rename in VS Code, so the Sublime bookmark stepping keys move to IntelliJ's ⌃⌥↓ / ⌃⌥↑;
        // ⇧⌘\ is Go to Matching Bracket, so Split Down has no key (VS Code's is the ⌘K ⌘\ chord).
        .nextBookmark: KeyboardShortcut(.downArrow, modifiers: [.control, .option]),
        .previousBookmark: KeyboardShortcut(.upArrow, modifiers: [.control, .option]),
        .splitDown: nil
    ]

    /// IntelliJ IDEA's macOS keys. ⇧⌘O is Go to File there (the keymap binds it, and the menu
    /// used to take it for Open Folder), ⇧⌘A is Find Action, ⌘F12 is File Structure, and tool
    /// windows are numbered (⌘1 Project, ⌘6 Problems, ⌘7 Structure, ⌘9 Version Control, ⌥F12
    /// Terminal). ⌃↵ runs the HTTP request at the caret, which frees ⇧⌘R for Replace in Files.
    private static let intelliJOverrides: [IDEMenuCommand: KeyboardShortcut?] = [
        .openFolder: nil,
        // ⌘S is Save All in IntelliJ, which saves every file whenever it saves one.
        .save: nil,
        .saveAll: KeyboardShortcut("s"),
        // Synchronize.
        .reloadAllFromDisk: KeyboardShortcut("y", modifiers: [.command, .option]),
        .goToFile: KeyboardShortcut("o", modifiers: [.command, .shift]),
        .goToSymbol: KeyboardShortcut("o", modifiers: [.command, .option]),
        .parameterInfo: KeyboardShortcut("p"),
        // ⌘= / ⌘- fold and unfold in IntelliJ, and it has no zoom key.
        .zoomIn: nil,
        .zoomOut: nil,
        // Next / Previous Splitter.
        .nextSplit: KeyboardShortcut(.tab, modifiers: .option),
        .previousSplit: KeyboardShortcut(.tab, modifiers: [.option, .shift]),
        .toggleDebugTool: KeyboardShortcut("5", modifiers: .command),
        .hideAllToolWindows: KeyboardShortcut(functionKey12, modifiers: [.command, .shift]),
        // ⇧⌘R is Replace in Path in IntelliJ; Send Request moved to ⌃↵ to free it.
        .replaceInFiles: KeyboardShortcut("r", modifiers: [.command, .shift]),
        // IntelliJ's Update Project, Push and Rollback. History has no default key.
        .gitPull: KeyboardShortcut("t", modifiers: .command),
        .gitPush: KeyboardShortcut("k", modifiers: [.command, .shift]),
        .gitRevert: KeyboardShortcut("z", modifiers: [.command, .option]),
        // IntelliJ's debugger keys. Pause has no default key there.
        .viewBreakpoints: KeyboardShortcut(functionKey8, modifiers: [.command, .shift]),
        .debugRunToCursor: KeyboardShortcut(functionKey9, modifiers: .option),
        .debugForceRunToCursor: KeyboardShortcut(functionKey9, modifiers: [.command, .option]),
        .debugForceStepInto: KeyboardShortcut(functionKey7, modifiers: [.option, .shift]),
        .debugSmartStepInto: KeyboardShortcut(functionKey7, modifiers: .shift),
        .showExecutionPoint: KeyboardShortcut(functionKey10, modifiers: .option),
        .debugResume: KeyboardShortcut("r", modifiers: [.command, .option]),
        .debugStepOver: KeyboardShortcut(functionKey8, modifiers: []),
        .debugStepInto: KeyboardShortcut(functionKey7, modifiers: []),
        .debugStepOut: KeyboardShortcut(functionKey8, modifiers: .shift),
        .debugStop: KeyboardShortcut(functionKey2, modifiers: .command),
        // Evaluate Expression and Quick Evaluate Expression, then Run / Debug (in context).
        .evaluateExpression: KeyboardShortcut(functionKey8, modifiers: .option),
        .quickEvaluate: KeyboardShortcut(functionKey8, modifiers: [.command, .option]),
        .runInContext: KeyboardShortcut("r", modifiers: [.control, .shift]),
        .debugInContext: KeyboardShortcut("d", modifiers: [.control, .shift]),
        .nextProblem: KeyboardShortcut(functionKey2, modifiers: []),
        .previousProblem: KeyboardShortcut(functionKey2, modifiers: .shift),
        // IntelliJ's macOS keys: F3 toggles a bookmark (so Toggle Line Breakpoint is ⌘F8 here),
        // ⌥F3 gives it a mnemonic, ⌘F3 lists them, ⌃⌥↓ / ⌃⌥↑ step through them.
        .toggleBreakpoint: KeyboardShortcut(functionKey8, modifiers: .command),
        .toggleBookmark: KeyboardShortcut(functionKey3, modifiers: []),
        .toggleBookmarkWithMnemonic: KeyboardShortcut(functionKey3, modifiers: .option),
        .showBookmarks: KeyboardShortcut(functionKey3, modifiers: .command),
        .nextBookmark: KeyboardShortcut(.downArrow, modifiers: [.control, .option]),
        .previousBookmark: KeyboardShortcut(.upArrow, modifiers: [.control, .option]),
        .goToTypeDefinition: KeyboardShortcut("b", modifiers: [.control, .shift]),
        .recentLocations: KeyboardShortcut("e", modifiers: [.command, .shift]),
        .commandPalette: KeyboardShortcut("a", modifiers: [.command, .shift]),
        .sendHTTPRequest: KeyboardShortcut(.return, modifiers: .control),
        .toggleSidebar: KeyboardShortcut("1", modifiers: .command),
        .toggleProblems: KeyboardShortcut("6", modifiers: .command),
        // ⌘K is Commit in IntelliJ, which opens the Changes tool window; ⌘9 (Version Control)
        // keeps working as a secondary key. The ⌘K ⌘D chord is unbound in that keymap.
        .toggleSourceControl: KeyboardShortcut("k", modifiers: .command),
        .toggleTerminal: KeyboardShortcut(functionKey12, modifiers: .option),
        // ⌥⌘E is Encapsulate Field in IntelliJ; Select In Project View is ⌥F1.
        .revealActiveFile: KeyboardShortcut(functionKey1, modifiers: .option),
        // Recent Changes. Sublime and Default leave it unbound; ⌥⇧C is free in the editor keymap.
        .recentChanges: KeyboardShortcut("c", modifiers: [.option, .shift]),
        // ⌥⌘T is Surround With.
        .newAgentChat: KeyboardShortcut("n", modifiers: [.control, .command])
    ]
}

extension IDEMenuShortcuts {
    /// Keys that run a command besides its menu shortcut (a SwiftUI menu item holds one key).
    static func secondaryShortcuts(in preset: KeymapPreset) -> [(command: IDEMenuCommand, key: String, modifiers: NSEvent.ModifierFlags)] {
        switch preset {
        case .intelliJ:
            // Version Control (⌘9), next to ⌘K.
            return [(.toggleSourceControl, "9", .command)]
        case .sublime, .default_, .vsCode:
            return []
        }
    }
}

/// Runs ``IDEMenuShortcuts/secondaryShortcuts(in:)`` in the key window's workspace. A local key
/// monitor, installed once at launch; a key it does not know goes on as usual.
@MainActor
enum IDESecondaryShortcutMonitor {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Only in the project's own window: Settings, a panel or a sheet has the keyboard otherwise.
            guard let workspace = IDEWindowRegistry.shared.activeWorkspace,
                  let window = workspace.window, event.window === window, window.attachedSheet == nil else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers ?? ""
            // IntelliJ's ⌃1 … ⌃0 go to the bookmark with that mnemonic. A digit nobody named is
            // left alone (⌃digit may be a system shortcut).
            if workspace.preferences.keymapPreset == .intelliJ, flags == .control, key.count == 1,
               key.first?.isNumber == true,
               workspace.bookmarkStore.bookmark(withMnemonic: key, project: workspace.project.rootURL) != nil {
                workspace.goToBookmark(mnemonic: key)
                return nil
            }
            for shortcut in IDEMenuShortcuts.secondaryShortcuts(in: workspace.preferences.keymapPreset)
            where shortcut.key == key && shortcut.modifiers == flags {
                workspace.perform(shortcut.command)
                return nil
            }
            return event
        }
    }
}

extension GoToFileShortcut {
    /// The menu key equivalent, or `nil` for double-tap Shift (which also removes the menu key).
    var menuShortcut: KeyboardShortcut? {
        switch self {
        case .commandP: KeyboardShortcut("p", modifiers: .command)
        case .commandShiftO: KeyboardShortcut("o", modifiers: [.command, .shift])
        case .optionCommandP: KeyboardShortcut("p", modifiers: [.command, .option])
        case .doubleShift: nil
        }
    }
}

extension View {
    /// Applies the shortcut `command` has under `preset`, or none when the preset leaves it unbound.
    func menuShortcut(_ command: IDEMenuCommand, in preset: KeymapPreset) -> some View {
        keyboardShortcut(IDEMenuShortcuts.shortcut(
            for: command,
            in: preset,
            goToFile: IDEPreferences.shared.goToFileShortcut,
            fileRevision: IDEPreferences.shared.menuShortcutRevision
        ))
    }
}
