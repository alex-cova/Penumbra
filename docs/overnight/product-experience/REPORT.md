# Product experience and discoverability

Second pass over the words in Umbra: onboarding, menus, the command palette, settings, errors, empty panels and notices.

- **Starting commit:** `deef0defe2b7540b5e38482fb518d9c0cf3ab6c7`
- **Branch:** `claude/project-thread-cvm144`, local commits only. Nothing was pushed or merged.
- **Status:** finished for this scope. **The app has not been built, run or looked at with these changes.** This work ran on Linux with no Mac connected, so every statement about the interface is a finding from the source. Build it and run both test suites before merging (see *Tests executed*).

## Assigned scope

User-facing strings, localization resources, help text, onboarding, empty states, and the terminology and discoverability documents. Visual primitives and business logic were out of scope.

## Does Umbra explain itself?

For an experienced developer, mostly yes: the settings and Git texts are precise and say what each choice does. For a first-time user, the starting commit fell short in four ways. It taught the wrong shortcuts, it named the same thing differently in different places, it reported missing tools without saying how to get them, and it left several panels empty without a next step. Those are the main fixes here.

| Journey | At the starting commit | Now |
|---|---|---|
| First launch | The tour asked for a folder first, which ended it, so the keymap page was easy to miss. Mode names were "Agentic" and "IDE". | Mode, shortcuts, finding, editing, then the folder. Modes are Editor, AI Mode and Terminal. |
| Open a project | Open Recent listed folders with the same name identically. | The folder they are in is added when names collide. |
| Locate a file | Hints showed one keymap's keys in all four. | Every hint reads the keymap in use, `keybindings.json` included. |
| Go to a symbol | The tour described it as searching the file. It searches the project. | Corrected in the tour. |
| Run a project | "No swift found on PATH", "No JDK found for debugging." | Names the tool, how to install it and where to choose it. |
| Run tests | The panel said "No test results". Rerun errors spoke of "verified invocations". | Says how to run a test, and what to do when a rerun is not possible. |
| Inspect a build failure | Messages pointed to a "Java" menu that does not exist. | They point to File ▸ Project JDK. The next-problem key is the real one. |
| Review Git changes | The menu said "Show Source Control", the panel is called Changes. | Changes everywhere. "Unstash…" opened a list, so it is "Show Stashes…". |
| Configure the agent | Messages said "in the agent settings". MCP settings named internal classes and permission bits. | They say Settings ▸ Agent. MCP settings say who can connect and what each switch allows. |
| Connect to a database | "Bind/Unbind Data Source", "expected count 1". | "Choose Data Source", "Disconnect This Console", "1 row". |
| Customize the editor | Searching Settings for "git" missed the Git options, which are on the Project page. The Sublime keymap was the default while another was titled "Default". | Search finds them. The old keymap is "Umbra Classic", and each keymap describes itself. |
| Recover from a missing tool | JavaScript debugging said "Set umbra.jsDebugPath". | Gives the download and the exact command. A missing Node.js is now told apart from a missing js-debug. |

## Findings and root causes

1. **Shortcuts were typed into strings.** Umbra has four keymaps and a user file, but tooltips, the welcome page, the tour and the palette held literal keys. Anyone not on the assumed keymap was taught wrong keys.
2. **No shared wording for repeated situations.** The same missing tool was worded separately in five or more places, and an untrusted project never said how to be asked again.
3. **Two vocabularies.** Menus followed IntelliJ, the palette followed Sublime and VS Code, and older names stayed behind after features were renamed.
4. **Text written for maintainers reached users:** class names, "this build", protocol terms, notes about licensing and redistribution.
5. **Palette titles lacked their object.** "Collapse", "Complete" and "Method Separators" only make sense inside a menu.

## Changes implemented

- **Shortcut text** has one source, `App/IDEShortcutText.swift`. The welcome page, tour, empty editor, sidebar and tool-window tooltips, inspection widget, breakpoint and hierarchy panels and palette rows all use it.
- **Onboarding**: page order, corrected descriptions, live keys, clearer mode and keymap names. It is reopened from Help ▸ Welcome Tour.
- **Command palette**: titles say what is acted on. Duplicate rows were removed. Old names, and the names VS Code, Zed and Sublime use ("Format Document", "Find All References", "Quick Fix", "Fold All"), still find the command.
- **Errors**: `App/IDEMissingTool.swift` words every missing tool. Refusals because of trust say that nothing ran and how to be asked again. Debugger, refactoring, Docker, Git, database, Gradle rerun and Java-version messages were rewritten.
- **Menus**: clearer Git, Navigate, View, Build and Help items, and distinct Open Recent entries.
- **Settings, agent and MCP**: consequences instead of internals. Language-server notes are written for the person installing the server.
- **Empty panels**: Run, Tests, Git, Worktrees and Spring say why they are empty and what fills them.
- **Consistency**: Git is capitalized, "Roll Back" is the verb, spelling is American. `docs/polish/TERMINOLOGY.md` records the vocabulary and the rules behind it.

Confirmations and notifications were reviewed too. The confirmations guard real loss or running outside code, so none was removed; several were reworded. No notification was added or removed.

**Localization.** `Localizable.strings` in the library, its SwiftGen output and all translations are untouched. The app itself has no localization system (known issue R-04), so its strings stay in English in the source.

## Files modified

146 files (129 app sources, 3 library sources, 1 package source, 9 test files, 4 documents), plus this report. The full list is `git diff --name-only deef0de..claude/project-thread-cvm144`. Most files changed by one to five lines. New files:

- `Umbra/Sources/Umbra/App/IDEShortcutText.swift`, `IDEMissingTool.swift`, `IDERecentTitle.swift`
- `Umbra/Tests/UmbraTests/IDEShortcutTextTests.swift`, `IDEMissingToolTests.swift`, `IDERecentTitleTests.swift`

Two changes are more than text. `EditorCommand`'s public initializer gained two defaulted parameters, `aliases` and `currentShortcut`, which breaks no caller. The JavaScript debugger checks for Node.js before js-debug, so the message names the right one.

## Local commits

- `af2d7b6` Onboarding: teach the chosen keymap, open a folder last
- `07ee5b8` Command palette: say what each command does and show its current key
- `cf8eed4` Read every shortcut in the interface from the current keymap
- `767b3ac` Errors: say what is missing and what to do next
- `0837d4c` Menus and commands: clearer names, other editors' names, distinct recents
- `1b90ded` Agent, MCP and test reruns: explain consequences, not internals
- `29300f8` Empty panels and toolbar buttons say what to do
- `7e2b1c4` Git and database wording, terminology rules, message tests
- `028342f` Open Recent entries as a small type; tour names its own menu item
- this report

## Tests executed

Run on Linux with Swift 6.2.3:

- Every changed Swift file was parsed. One file, `Debug/DAPClient.swift`, reports a parse error at line 382 that is identical at the starting commit; this change does not touch that code.
- `check-design-tokens.sh`, `check-modal-alerts.sh` and `check-process-spawning.sh` passed.
- The shortcut-text code was compiled in Swift 6 mode against stand-ins for AppKit and SwiftUI and run for all four keymaps.
- `IDERecentTitle` was compiled and run on the five cases of its test. `IDEMissingTool` was type-checked.
- The palette's matcher was run over the real titles and aliases: all 11 names tested found the intended command first.
- Every removed string was searched for in the test, UI-test and audit code, and the affected expectations were updated.

**Not run:** `swift test` for the root package and for `Umbra`, the UI tests, and any type check of the app target. The new and edited XCTest cases have never been executed. Parsing does not catch type errors, so expect to build first.

Test expectations edited, each because the text it asserts changed: `CommandCompletionTests`, `IDELanguageModuleTests`, `IDEXcodeIndexDatabaseTests`, `IDEAIModelChoiceTests`, `IDEAgentProviderTests`. `COMMAND_REFERENCE.md` was updated by a script that first reproduced the committed ordering; `CommandReferenceTests` confirms it on a Mac.

## Before and after

Source lines in the app that contain a literal shortcut (comments and the audit probe excluded): 73 before, 43 after. The rest are fixed keys (⌘S, Return in a find bar), descriptions of one keymap, or the items listed below. No performance measurement was made; no typing, layout or rendering path was changed.

## Remaining issues

- **Keys still typed in**, because the menu items themselves are literal today: AI Mode ⌃⌘I (`IDEWelcomeView`, `IDEBrowserTools`), Git Workspace ⌃⌘V (`IDELeftSidebar`), agent chats ⌥⌘T, ⌥⌘] and ⌥⌘[ (`IDEWorkspace+Palette`, `IDEAgentPanel`, chat help text), and ⇧F7/F7 in the diff viewer.
- The js-debug path has no setting. The message carries a Terminal command, which works but is a poor first experience.
- The app is English only (R-04).
- "Inline Proposal" in editor actions and "inline suggestion" in Settings are the same thing. A test pins the current names, and the aliases cover searching.
- "Multibuffer" is used without an explanation.
- Tooltips mix Title Case and sentence case for small actions ("Move up", "Move Up"). Left alone as cosmetic.

## Cross-domain recommendations

- **Keyboard:** once `IDEMenuCommand` has cases for AI Mode, Git Workspace and agent chats, replace the literals above with `menu:` or `IDEMenuShortcuts.displayString(for:)`.
- **Settings:** give js-debug and lldb-dap a path field beside the other tools, then shorten `IDEMissingTool.javaScriptDebugger`. Consider moving Version Control from the Project page to a Git page.
- **Visual:** the longer empty-panel texts are centered and wrap. Check them in a narrow panel.
- **Reliability:** disabled Git, Run and Debug items cannot say why they are disabled. A tooltip or a disabled reason line would need logic.
- **Actions in errors:** many messages name a menu or a settings page. A button that opens it would be better.

## Integration risks

- The most likely conflicts are `Workspace/IDEWorkspace+Palette.swift` and `App/Menus/*` (the keyboard branch adds commands there), `EditorActionID.swift` with `COMMAND_REFERENCE.md` (text editing), and `IDEFirstRunGuideView`, `IDEWelcomeView`, `IDESidebarTab`, `IDEToolWindows` and `IDERunPanel` (visual and SwiftUI work).
- After merging another branch that adds actions, regenerate the reference: `UPDATE_COMMAND_REFERENCE=1 swift test --filter CommandReferenceTests`.
- `IDESidebarTab` and tool-window descriptors now take `menuCommand:` instead of a `shortcut:` string. A branch that adds a tab with the old parameter will not compile until changed.
- New tests elsewhere that assert old wording will fail. The likely ones are missing-tool, trust and Source Control texts.

## Unverified behavior

- Layout of longer strings: the tour, the MCP settings, tooltips and the empty Run and Tests panels.
- That the tour and the welcome page refresh when the keymap changes while they are open.
- That VoiceOver reads the new labels and hints well.
- That each missing-tool message appears in the right place when the tool is really missing.
