# Product inventory

Starting commit `776866ea` (2026-12-22), branch `development`. Sizes are Swift lines / files under `Umbra/Sources/Umbra`.

## Packages

| Package | Role | May depend on the app? |
|---|---|---|
| Root `Package.swift` | `Penumbra` (text engine), `EditorIntelligence`, Java/Swift/TypeScript intelligence, `HexKit`, `PerfHarness` | No. App Store safe |
| `Umbra/` | The app, the ACP bridge, `UmbraTests` | - |
| `Packages/AgentKit`, `AgentKitMLX`, `AgentKitApple` | Agent loop, on-device models, Apple's model | No |
| `Packages/DatabaseKit`, `GitIntelligence`, `SubprocessKit` | Databases, git CLI, child processes | No |
| `Packages/Luna`, `Packages/TreeSitter` | Diagram layout, grammars | No |
| `Tools/AgentEval`, `Tools/PerfHarness` | Agent evaluation, performance harness | - |

## Architecture in five lines

- **Entry:** `UmbraMain` → `UmbraApp` (a window group and a Settings window) → `IDEWindowScene` → `IDERootView`.
- **Windows:** one `IDEWorkspace` per window, found through `IDEWindowRegistry`. Features are controllers behind narrow host protocols (`docs/IDEWORKSPACE_DECOMPOSITION.md`).
- **Rendering:** `TextView` → `TextInputView` → `LayoutManager`/`LineController` → Metal. Text is a piece tree over a memory-mapped file.
- **State:** `@Observable` objects; fast-changing state has its own object (`IDEEditorPosition`). `IDERootViewInvalidationTests` guards what re-evaluates.
- **Design system:** `DesignSystem/IDEAppearance.swift` tokens over four colour schemes in `IDEThemeStore`; shared controls in `SharedUI/`.

## Domains

| Domain | Code | Size |
|---|---|---|
| Application shell | `App`, `Workspace`, `SplitView`, `DesignSystem`, `SharedUI`, `WelcomeBackgrounds` | 25,254 / 163 |
| Explorer, bookmarks | `Explorer`, `Bookmarks`, `FileWatching` | 5,354 / 18 |
| Editor chrome | `Editor`, `MultiBuffer`, `Vim`, `TextTools`, `ManualInjections`, `Completion` | 17,613 / 77 |
| Language intelligence | `Intelligence`, `Languages`, `LanguageServers`, `Swift`, `TypeScript`, `Inspections`, `Spring`, `StructuralSearch` | 17,960 / 96 |
| Panels and search | `Panels` (Find in Files, Problems, Usages, hierarchies, test results) | 7,153 / 34 |
| Git and GitHub | `Git`, `GitWorkspace`, `GitHub`, `Diff`, `LocalHistory` | 24,746 / 131 |
| AI and ACP | `Agent`, `MCPServer` | 48,461 / 224 |
| Terminal | `Terminal`, `Panels/IDETerminalPanel` | 4,481 / 17 |
| Database | `Database` | 10,799 / 50 |
| Build, run, test, debug | `Projects`, `Run`, `Debug`, `Coverage`, `Profiler`, `HeapDump`, `DependencyAudit`, `Docker` | 30,338 / 108 |
| HTTP client | `HTTP` | 10,854 / 39 |
| Settings | `Settings`, `Saving`, `Telemetry` | 9,473 / 47 |
| Viewers | `HexEditor`, `CSVPreview`, `Diagrams`, `SwiftUIPreview`, `PhotoEditor` | 19,160 / 103 |
| Project creation, recovery | `ProjectWizard`, `Recovery` | 2,853 / 15 |

## Surfaces to photograph

- **Window modes:** editor, AI (Chat, Code), git, terminal.
- **Sidebar tabs:** Explorer, Structure, Changes, GitHub, Breakpoints, Bookmarks, History, Spring, Database.
- **Bottom tabs:** Terminal, Docker, Run, Gradle, Maven, npm, SwiftPM, Xcode, HTTP, Database Results, Problems, Type and Call Hierarchy, Usages, Test Results, Coverage, Debug, History.
- **Tab kinds:** text, image, diff, diagram, hex, profile, heap dump, multibuffer.
- **Overlays:** palettes, find, Find in Files, completion, hover, notifications, sheets.
- **Settings pages:** General, Editor, Inlay Hints, Saving, Appearance, Markdown, Terminal, Docker, Project, GitHub, Privacy, Agent, and one per language module.

## Existing evidence this pass builds on

`docs/PREMIUM_UX_PLAN.md`, `docs/audit/**`, `audit/REPORT.md`, `audit/intellij/**`, `docs/PERFORMANCE_RULES.md`, `docs/RELEASE_CHECKLIST.md`. Their shared gap: almost nothing was looked at in the running app.
