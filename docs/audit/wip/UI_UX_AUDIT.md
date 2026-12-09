# UI and UX audit

Fifty-three AppKit-window integration tests passed across splits, tab drag and retention, focus, Explorer, database and Gradle workflows. Four isolated runs of the current Debug app also passed 22 harness checks. The tests instantiate production components and exercise window behavior. Machine preflight prevented current XCUITest automation. The app probes exercised editor actions, excluded folder visibility/search, project replace/undo and navigation to a reported Xcode failure. Some steps invoke a production handler. No current human-input, pixel or VoiceOver inspection was performed.

| Workflow | Observed evidence | Functional gap or verification |
| --- | --- | --- |
| Find Action / Go to File | Palette controller and symlink suites, previous window-probe-palette | Check late-result Enter, focus restoration after Escape, filesystem alias identity, and conflict handling under the system keymap |
| Editor tabs, splits and sidebars | 53 in-process window passes; previous editor-panels and tab probes | Confirm command focus follows the active pane and restores across settings/agent/GitHub sheets with keyboard-only navigation |
| Editor accessibility | `TextInputView+Accessibility.swift` exposes editing and selection state; editor accessibility fixtures execute in root suite | Verify AX selected ranges across Unicode, multi-caret editing, wrap, inlays and alternate rendering. VoiceOver focus outside the editor remains open |
| Explorer and exclusions | `IDEFileTreeView.swift:571-615,694,777-810` supplies expansion and labels and handles row activation; symlink/exclusion fixtures | Confirm selected/expanded state announcements and keyboard activation. Exclusion save errors currently have no UI feedback |
| GitHub sign-in/browse/publish | Welcome, File menu, sidebar and palette reach typed sheets. `IDEGitHubPublishSheet.swift:100-117` offers Publish/Resume/Cancel and announces status | Check auth, cancellation, error recovery and trust-sheet focus with system interactions. Resumed approval should name the effective target and commit |
| Run, Debug, Problems and Test Results | Window probes and real toolchain test establish launch and reporting | The isolated active-workspace app fixture reached a failing assertion. A separate real-toolchain provider fixture imported the failed row with no source location. Xcode-target debugging is explicitly disabled in the run provider |
| SQL console and result grid | SQLite cases execute app model methods, including cancellation and staged edits | Parameterized chart prompt times out on clean HEAD. Verify focus and cancellation across the new chart console |
| ACP adapters and conversation | Deterministic tests plus historical isolation and approval probes | System interaction with install/update, provider unavailability and closing a pending approval remains open |

## Established IDE conventions

IntelliJ IDEA combines actions, settings, files and symbols under Search Everywhere. Umbra has file/action entry points and dedicated symbol navigation. Independent surfaces are a valid design choice. The functional release check is whether users can discover each action from menus or palette, see the effective keybinding, resolve a conflict and return focus to the prior editor. [IntelliJ Search Everywhere](https://www.jetbrains.com/help/idea/searching-everywhere.html)

Zed makes the Command Palette a principal action entry point and documents key contexts. Umbra exposes a keymap and menus and has WIP work to unify dispatch and show keybinding errors. Validate the binding across editor, Find, Terminal and a sheet with conflicting local shortcuts. Appearance, panel density and shortcut defaults are product preferences. Context routing and inaccessible actions are functional concerns. [Zed Command Palette](https://zed.dev/docs/command-palette) · [Zed key bindings](https://zed.dev/docs/key-bindings)

IntelliJ's documented Safe Mode makes the trusted state explicit when opening a project. Umbra's service-specific consent screens need coherent messages when builds, language tools or external agents are unavailable or denied. Check that background work shows progress, cancellation exits that state and missing dependencies name the settings/remediation path. [IntelliJ project security](https://www.jetbrains.com/help/idea/project-security.html?section=macOS)
