# Keyboard-first developer experience: report

**State:** finished, awaiting a build and a hands-on check on a Mac.
**Starting commit:** `deef0de` (Update Sparkle appcast for 1.7.11).
**Branch:** `claude/project-thread-2vwxxr`, local commits only. Nothing was pushed or merged.

> **Nothing here was compiled against AppKit or SwiftUI, and Umbra was never launched.** The work ran on Linux, where neither package builds. Every finding is from reading source. See [Unverified behavior](#unverified-behavior) before merging.

## Assigned scope

Command registration, keyboard shortcuts, focus infrastructure and accessibility metadata: operate Umbra without a mouse, find focus stealing, audit VoiceOver, and add deterministic tests for routing and focus.

Read first: `docs/polish/00` to `10`, `CLAUDE.md` files, and recent history. The polish campaign listed VoiceOver speech and reading order as unchecked (`09-REMAINING-ISSUES.md`), and that is still true of anything heard.

## Findings, causes and changes

### Focus stealing

| Problem | Root cause | Change |
|---|---|---|
| A file rewritten by the agent, git or another program pulled the keyboard from the chat or terminal into the code | `applyState` focused the editor on every load, including a reload of the same document | A reload leaves the keyboard alone. The Reload button in the banner still focuses the editor |
| A shell took the keyboard when a tab closed, output arrived or a window was restored | The terminal view focused itself whenever it became active | It focuses only when a request is pending |
| An agent command's tab covered the shell being typed in | A new output tab was always selected | It waits in the tab bar while a shell has the keyboard |
| A pane that was empty when asked for kept the request, and took the keyboard when its list appeared later | Sidebar requests never expired | They expire after 3 seconds. Bottom-tab requests expire after 1 second, except a shell's |
| A window restored in AI, Terminal or Git mode focused the hidden editor | Startup always focused the editor | It does so only in editor mode |
| A type or call hierarchy that resolved slowly would interrupt typing | The result opened after an await | It takes the keyboard only if the caret has not moved |

### Panels that did not take the keyboard when asked

- Bottom tabs (Problems, Usages, Git, Test Results, Run, Debug, consoles, Docker, coverage and others) opened with the keyboard still in the editor. Shortcuts, menus, the palette and Go to Tool Window now use `showAndFocus`. Clicking a tab, or a run opening one, still does not move the keyboard.
- Go to Tool Window did nothing for a window that was already open. It now focuses it.
- Find Usages, file and line history, hierarchies, structural search and View Breakpoints now end in their results. Structural search closed its sheet by focusing the editor, after the results had asked for the keyboard.
- The Spring tab never answered its shortcut. Its bean, endpoint and application lists now do.
- In the AI chat list, the first arrow key moved the caret to the message field, so the second never reached the list. Arrows now stay in the list, and Return goes to the message field.

### Closing things

- Cancelling the palette returns the keyboard to the view that had it, not always the editor. Notifications and the first-run guide do the same (`KeyboardFocusBookmark`).
- Escape now closes the sheets that had only a Return button (Agent Schedules, Agent Usage, AI Models, Heap merged paths), Photo Export, Hex Go to Offset and the sorted-query popover.
- Hex: Find takes the keyboard, Return finds the next match, and Escape goes back to the bytes. The viewer now focuses its canvas instead of the view around it.

### Tab

- **Settings was a keyboard trap.** Tab in the category list always went back to search, so the settings themselves could not be reached.
- Covered or hidden panels stayed in the Tab loop, and their buttons still answered shortcuts. They are now disabled while covered. This includes the window behind the first-run guide.

### Shortcuts

- **Preset bindings that could not fire.** Bindings on brackets and shifted symbols were compared with what the key typed after Shift, or by key code only. One key press now stands for its character, its unshifted character and its key code, tried in that order.
- **A user's binding lost to the menu bar.** Menus see a key before the editor. A key bound in `keybindings.json` is now removed from any other menu item, and arrows, function keys, Return and similar keys can be bound to menu items.
- **Six menu shortcuts were fixed in code**, so they ignored the keymap, could not be rebound and escaped the conflict test. They are now ordinary commands. This is finding IR-04 of the independent review.

| Command | Before | Now | Why it moved |
|---|---|---|---|
| Next / Previous Agent Chat | ⌥⌘] / ⌥⌘[ | ⌃⌘] / ⌃⌘[ | Collided with fold and unfold (code block in IntelliJ) |
| New Agent Chat, IntelliJ only | ⌥⌘T | ⌃⌘N | Collided with Surround With |
| New Agent Chat (others), AI mode, Terminal mode, Git workspace | ⌥⌘T, ⌃⌘I, ⌃⌘T, ⌃⌘V | unchanged | Now rebindable |

- The inspection toolbar took ⌘R and ⌃⌥↑ / ⌃⌥↓ from the whole window. They now work only while its results have the keyboard.
- The secondary shortcut monitor also fired in Settings and over sheets. It now runs only in the project's own window. (Its code is in `7b07cff`, although the subject of `aace055` mentions it.)
- Photo editor keys such as R were window-wide or never reached the canvas. The canvas now takes focus and owns them.

### Command palette

More than 40 menu commands were missing, including Settings, New File, Save, bookmarks, breakpoints, Clone, Stash, terminal panes and Set Syntax. Find Action now has them.

### VoiceOver

- Rows driven by taps had no press action. Rows across Git, debug, tests, coverage, bookmarks, history, hierarchies, build tools, run configurations and agent lists now have press and open actions, plus selected and expanded states.
- Lists draw their own selection and keep focus on the scroll view, so VoiceOver stayed silent on arrow keys. They now speak the new row. So do completion, the palette, code actions, navigation choices and Find Next. Speech text is built only while VoiceOver runs, and a completion refresh while typing stays silent.
- Meaning shown only by color or icon is now in words: test results, git status letters, notification severity, coverage and inspection state.
- Toasts are announced. Their Show More and View in Notifications links were text inside a button that could be disabled, and are now real buttons.
- Icon-only buttons and Close Tab actions have names.
- Structure and both hierarchy lists now scroll to the row the arrows select.

## Files modified

147 before this report: 11 in `Sources/Penumbra`, 4 in `Tests/PenumbraTests`, 13 in `UmbraTests`, 2 `CLAUDE.md` files and the rest in the app. New source files:

- `Sources/Penumbra/EditorChrome/KeyboardFocusBookmark.swift` (public API) and `VoiceOverSpeech.swift`
- `Umbra/Sources/Umbra/SharedUI/IDEListAccessibility.swift` and `IDESheetDoneButton.swift`
- `Umbra/Sources/Umbra/Workspace/IDEWorkspace+MenuPalette.swift`

`git diff --stat deef0de..HEAD` lists them all. The rule for who may move the keyboard is in `Umbra/CLAUDE.md`.

## Local commits

- `07b790b` Keep covered and hidden panels out of the Tab loop
- `e4176bd` Move the keyboard into bottom tabs only when the user asks
- `cddfeb4` Make bracket and shifted-symbol bindings fire
- `aace055` Scope the inspection keys and the secondary shortcuts to where they apply
- `7b07cff` Let keybindings.json rebind every menu item and win over the menu
- `ad6e686` Give the keyboard back to the view that had it
- `e73c09a` Reach every menu command from Find Action
- `b812d06` Put the keyboard in the results a command was asked for
- `ff0f66b` Give list rows VoiceOver actions, states and speech
- `11e56d3` Let Escape, Tab and Return do their job in sheets and viewers
- `728ef71` Keep the keyboard where it is when a file reloads by itself
- `65b69dc` Keep the arrow keys in the AI chat list
- `df19df9` Give the Spring lists the keyboard and drop stale sidebar requests
- `25169f4` Leave the keyboard in the structural search results
- `c3f0dde` Write down who may move the keyboard
- `6036af1` Keep Tab inside the first-run guide

plus the commit that adds this report.

## Tests

45 tests were added and no existing assertion was changed or removed.

| Check | Result |
|---|---|
| Linux harness: the real keymap, menu shortcut, bottom panel, terminal and sidebar controller sources and tests, against hand-written stand-ins for AppKit and SwiftUI | 147 tests, 0 failures, last run before `65b69dc` was committed |
| Swift parser on every changed file | No syntax errors |
| `swift test`, either package | **Not run**, needs a Mac |

The harness lives outside the repository. Two of its files, `IDEKeybindingFileTests` and `IDEKeymapPresetTests`, are trimmed copies of the real tests. Later commits touched no source it covers.

**New tests that have never run:** `KeyboardFocusTests`, `IDEMenuPaletteTests`, `IDEReloadFocusTests`, and the additions to `CompletionPanelViewTests`, `HexWorkspaceTests`, `IDEAIChatTests`, `IDEHierarchyControllerTests`, `IDENotificationCenterTests` and `IDESidebarFocusTests`.

**Measurements:** none. The changes that touch typing are a few extra dictionary lookups for a key press with ⌘, ⌃ or ⌥, and a VoiceOver check when the completion selection moves. Plain typing resolves one chord, as before.

## Unverified behavior

Check on a Mac, in this order:

1. Both packages build without new warnings. The type checker has not seen any of this.
2. `caffeinate -u -d -i -s swift test`, then the same with `--package-path Umbra`.
3. Let the agent edit the open file while typing in its chat. The caret should stay in the chat.
4. Open each bottom tab by shortcut, move with the arrows, then press Escape.
5. Settings: search, Tab to the list, Tab to the pane, and Shift-Tab back.
6. Sheets: Escape and Return. `IDESheetDoneButton` relies on a hidden second button.
7. ⌥⌘[ and ⌥⌘] fold and unfold with two agent chats open. Try a non-US keyboard layout too.
8. With VoiceOver on: arrow through the Explorer, Changes and Test Results, and listen for rows spoken twice.
9. Controls inside covered panels are now disabled. Look for dimming while a panel animates.

## Remaining issues

- Next and Previous Editor Group have no key outside IntelliJ. Existing tests pin that, so I left it. I recommend ⌥Tab and ⌥⇧Tab, as in IntelliJ. Both commands are in the palette and can be rebound.
- The text encoding picker and similar status bar menus have no palette command.
- Expanding a tree row with the arrows does not speak "expanded".
- The palette's Docker command shows the tab without focusing it. The discoverability thread is editing that file.
- The Spring Configuration and Runtime sections do not take the keyboard from the shortcut.
- Consoles of run sessions behind the selected one stay in the Tab loop.
- Not reviewed: photo redaction and slider controls, the stream trace window and hex inspector rows.

## Cross-domain recommendations

**Discoverability thread:** some text still shows the old agent chat keys (palette rows, the New Chat tooltip in `IDEAgentPanel`, agent help). Its `IDEMenuShortcuts.displayString(for:)` should supply them after integration.

**Visual craftsmanship thread:** please review these edits to shared files:

- `Workspace/IDERootView.swift`: `.disabled(...)` on covered areas, an editor-mode check at startup and one VoiceOver action.
- `App/IDEStatusToast.swift`: the two links moved below the card's button, a small layout change. The body was not re-indented, to keep the diff small.

**Regression thread:** `IDEMenuShortcutsTests` can only see shortcuts declared in `IDEMenuCommand`. A test that rejects a literal `.keyboardShortcut("x"…)` in `App/Menus` would stop the collision from returning.

## Integration risks

Trial merges in a scratch clone, against the copies the other threads had saved at the time:

| Branch | Textual conflicts |
|---|---|
| product-experience | `IDEGitMenu.swift`, one line. Keep its title, "Show Changes", with this branch's action |
| visual-craftsmanship | `IDEAgentSuggestionList.swift`, one line. Keep its `IDERowFill` and drop the trait line under it |
| swiftui-architecture, code-hygiene, reliability | None |

The text-editing, performance and regression branches had no saved copy to try. A clean textual merge does not prove that the result compiles. `IDEMenuCommand` has six new cases, so any exhaustive `switch` over it needs them.
