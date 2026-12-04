# Handoff: Explorer row re-evaluation (Phase 9, optional)

Read first: `audit/intellij/HANDOFF.md` (rules for everything), `audit/intellij/probe/README.md` ▸ "Body counters and observation fires", `docs/PERFORMANCE_RULES.md`, root `CLAUDE.md`, `Umbra/CLAUDE.md` ▸ "What re-evaluates while editing".

Branch `intellij-parity-phases-a-d`, last relevant commit `1f343f47`. **Commit or push only when the user asks.** Parity scores in `INTELLIJ_PARITY.md` are not changed without asking.

## Verdict first

This is **not a defect found by measurement; it is a small, bounded cost the previous agent chose not to fix.** Do the work only if the user still wants it after reading "Risk". The default recommendation is to leave it and spend the time on the unattributed 305 ms main-thread stall at the `synced` step (see "Not this task").

## The observation

`real-project-errors` on balatro4j (Release) reports `IDEFileTreeRow` body evaluations: 20 on each of the steps `trust-sheet`, `before-trust`, `trust`, `open-java`, `add-0`, and 40 on `synced`; 140 over the whole run. The parent `IDEFileTreeView` evaluated **7 times** in the run, so 140 = 7 x 20 visible rows.

Each of the 7 parent evaluations matches a real state change: the project tree loading (3), the file opening (1), the Gradle model landing and the External Libraries section arriving (2), the first edit adding the unsaved dot (1). Typing after the first edit (`add-1` to `add-5`, the quick-fix steps) evaluates the Explorer **0** times. So there is no per-keystroke or per-sync-second churn. The cost is 20 small row bodies a handful of times per project open.

## Why every row re-evaluates when the parent does

`IDEFileTreeView.body` (`Umbra/Sources/Umbra/Explorer/IDEFileTreeView.swift:60`) builds `IDEFileTreeRow` (declared near line 537, row body near 558) for each visible item inside a `LazyVStack` (`ForEach(nodes)`, rows built at about lines 87 to 112). Each row gets three closures: `onToggle: { toggle(item) }`, `onSelect: { project.selectedPath = item.node.id }`, `onOpen: { onOpenFile(item.node.url) }`. Closures never compare equal, so SwiftUI treats every row's inputs as changed on every parent evaluation. Rows are already wrapped in `IDEOwnObservationScope` (line ~504), so selection and rename state are read in the row's own body and a click does not re-run the parent.

## What a fix would be

Make unchanged rows skip their body. Two ways:

1. **EquatableView on a value-only row.** Split the row's inputs into an `Equatable` value (node id and name, depth, isExpanded, canDisclose, isSelected, isOpen, isUnsaved, isRoot, isExcluded, isRenaming, filterQuery, gitStatus, gitNoun, folderRole) and `.equatable()`. The closures must then be **not part of the comparison**, which is exactly the risk below.
2. **Safer:** pass no per-row closures. Give the row an `id` and one stable `actions` object (a reference type held by the tree) with `toggle(id)`, `select(id)`, `open(id)` that look the item up at call time. Then there is nothing stale to capture and equality on the value inputs is sound.

## Risk (why it was not done)

- **Stale closures.** `toggle(item)` is a method on the `IDEFileTreeView` struct, so the closure captures a copy of the struct: `flattenPackages`, `compactMiddlePackages`, `sortOrder`, `foldersOnTop`, `showExcludedFiles`, `javaSourceRootPaths`, `nameFilter`, `collapsedWhileFiltering` (a `Binding`), `openPaths`. If rows are skipped when their value inputs are equal, a row keeps an old closure. After the user changes Flatten Packages, the filter, or the sort order, a row whose displayed values did not change could toggle or open using the **old** settings (wrong expansion key, wrong filter-collapse set). That is a behaviour bug with no visible symptom until clicked. Option 2 above removes it; option 1 with closures excluded from `==` does not.
- **Selection and rename state** must keep being read inside the row's own scope (`project.selectedPath`, `project.renamingPath`); an `Equatable` row that captured them by value would stop repainting a selection.
- **Accessibility and typeahead**: rows carry `accessibilityAddTraits(.isButton)` and labels built from `displayName`; the tree owns keyboard navigation (`IDETypeaheadBuffer`, `focusRequestID`, `consumeFocus`). Keep all of it working.
- **The gain is small** and is not visible in the stall numbers (worst stall 571 ms is the Gradle trust sheet). Do not claim a latency improvement.
- The External Libraries rows (`IDEExternalLibraryRow`, `libraryRows`, same file) have the same shape; leave them alone unless the change is trivially the same.

## Acceptance

1. **Behaviour unchanged.** Run `caffeinate -u -d -i -s swift test --package-path Umbra --filter "Explorer|FileTree|ProjectModel|Flatten"` and the existing `Umbra/Tests/UmbraTests/IDEExplorerRenderCostTests.swift` (it already bounds render cost; extend it, do not loosen it). Add a test that changes a setting (flatten packages, a filter, sort order) **without changing any row's displayed values** and then toggles and opens a row, asserting the new setting is used. This is the test that would catch a stale closure.
2. **Counters.** `IDEFileTreeRow` per project-open step drops (target: rows whose inputs are unchanged do not evaluate; `IDEFileTreeView` stays at about 7 per run). Measure with the probe, Release, balatro4j:
   ```
   export JAVA_HOME=/Users/alex/.sdkman/candidates/java/25.0.4.1+1-tem   # a JDK balatro4j's Gradle 9.4.1 supports; JDK 27 fails the sync
   python3 -I audit/intellij/probe/run_probe.py --release --scenario real-project-errors --fixture /Users/alex/Developer/balatro4j --timeout 700
   ```
   Read the `bodies in ...` and `bodies over the run` lines. A Release build is about 5 to 8 minutes: run it in the background and wait on the process itself, not on a launcher shell. **Latency numbers on this machine vary (450 ms vs 2 s medians on identical binaries when WindowServer is busy); repeat before believing any latency or stall figure, and never use Debug timings.**
3. Typing and scrolling paths stay bounded by visible rows (`docs/PERFORMANCE_RULES.md`); nothing here may do work proportional to the project size.
4. Libraries (`Sources/Penumbra`, `EditorIntelligence`, `JavaIntelligence`) must not be touched: this is Umbra-only.

## Not this task

- **The 305 ms main-thread stall at the `synced` step** (about 23.6 s into the run) is still unattributed and is the real Phase 9 lead. `sample` shows 1.1 s of SwiftUI layout (`NSHostingView.layout`) with no app frames symbolised.
- `IDEStatusBarPanel` evaluated 94 times in the run (split by step first; the typing loop may be legitimate position updates).
- The 573 ms stall at the `trust` step is the Gradle trust sheet's animation (plan item 11), not an app block.

## Already done in this area (do not redo)

- Body counters on the root, toolbar, status bar, left sidebar, editor layout and tabs bar, Explorer and rows, Structure, Problems, Gradle panel and terminal panel; per-step deltas in the probe report (`bodies`) and observation-fire counts (`observed`, `ObservationFireCounter` in `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift`).
- Fixed (`1f343f47`): the left sidebar and terminal panel re-evaluated about 140 times during a sync because git state cycled `.loading` / `.unavailable` in a non-git folder; now 0.
- Fixed (`c2f576bf`): `noteExternalChange` refreshed the whole presentation on every watcher batch.

Ask the user before committing, pushing, or changing any score.
