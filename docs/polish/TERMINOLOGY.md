# Terminology and wording

| Say | For | Not |
|---|---|---|
| Local History | Umbra's own saved revisions of a file | History |
| Git History | The commit graph | History |
| Changes | The working tree's edited files | Source Control |
| Data Source | A database connection | Connection, database |
| Tool Window | A sidebar or bottom panel tool | Pane, tab |
| Move to Trash | A file that can be restored in Finder | Delete |
| Delete | Something that cannot be restored | Remove |
| Remove | Taking an entry off a list; the thing itself stays | Delete |
| Discard | Throwing away edits | Revert, reset |
| Agent | The coding assistant that can change files | Bot, assistant |
| Chat | A conversation without a project | Agent |
| Editor, AI Mode, Terminal | The three things a new window can open as | IDE mode, Agentic mode |
| Command Palette | The list of every command | Find Action, Actions |
| Explorer | The project's file tree | Project sidebar, navigator |
| Umbra Classic | The keymap Umbra first shipped with | Default (Sublime Text is the default) |
| Code Block | What folding collapses and expands | Region, "Collapse" alone |
| Roll Back | Undoing one change or a transaction, as a verb | Rollback |
| Git | The product, in every sentence | git, except when showing a command to type |

## Rules
- Buttons and menu items use Title Case; a title ends in `…` when it asks for more before acting.
- Switches and explanations use sentence case. Existing Settings pages mix both; new ones follow this.
- An error says what happened, what it affected and what to do next. No "please", "sorry" or "successfully".
- Shortcuts are written with key symbols and names (`⌘F1`), never key codes. Text that names a shortcut reads it from the current keymap (`IDEMenuShortcuts.displayString(for:)` for a menu command, `IDEPreferences.displayString(for:)` for an editor action); a key typed into a string is wrong in the other keymaps.
- Palette commands of a feature carry its name first (`Git: Push…`, `Database: New Data Source…`). General commands (editing, View, Run) carry none. A renamed command keeps its old name in `aliases`, and `CommandRegistry+BuiltInActions` holds the names other editors use.
- A missing command-line tool is worded in `IDEMissingTool`, so every feature that needs it says the same thing and how to get it.
- A refusal because of trust says that nothing ran and how to be asked again.
- An empty panel says why it is empty and names the control that fills it.
- American spelling: color, analyze, license.
- Never name builds, keys in the code, or internal modules in the interface.
