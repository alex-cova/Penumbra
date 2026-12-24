# Performance and memory efficiency: second pass

- **Starting commit:** `deef0de` (Update Sparkle appcast for 1.7.11)
- **Branch:** `claude/project-thread-23dllx`, local commits only, nothing pushed
- **Scope:** backend services, caches, indexing, background work and the benchmarks for them. Editing
  semantics, visual components and SwiftUI structure belong to other threads and were left alone.

## What to know first

1. Eleven code commits. Ten carry regression tests that ran here (one extra test needs a Mac). The last is a small
   change in app code that could only be reviewed and type-checked as a cut-down copy.
2. **There was no Mac.** The `Umbra` app and the AppKit `Penumbra` target cannot be built on Linux, so app-side
   wiring is reviewed at source level only. Everything under "Measured" ran on Linux. Ratios carry over; absolute
   milliseconds do not.
3. The largest wins, in the order a user would notice them:

| Situation | Before | After |
|---|---:|---:|
| Find in Files, one 500 KB minified file with 2,000 hits | 37 s, 1,025 MB kept | 0.05 s, 0.9 MB kept |
| Swift usage counts after each pause in typing (4,129-file project) | 7.0 s CPU | 3 to 11 ms |
| Search in open documents, 20,000 hits | 9.2 s | 0.11 s |
| Agent chat list, refreshed after every step on the main thread (41 chats of 0.6 MB) | 129 ms | 0.65 ms |
| Generic symbol index, 10 documents | 62.8 MB | 17.5 MB |

## Method

- **Hardware:** 4-core x86_64 virtual machine, 15 GB RAM, Ubuntu 24.04, Swift 6.3 release toolchain.
- **Build:** `-c release`, whole module, same flags (`-enable-testing`) for both sides. Baseline is a separate
  worktree at `deef0de`. Tests ran on debug builds, because the Linux *release* runtime crashes in
  `TaskLocal.withValue` on both versions.
- **Runs:** before and after were alternated twice with nothing else running. Tables show the median and p95 of the
  second round unless a range is given. n is small (3 to 30), so p95 is close to the maximum and p99 is not claimed.
- **Memory:** bytes in use reported by `mallinfo2` after `malloc_trim`, not resident size.
- **Harness:** a throwaway package outside the repository compiles the portable targets against small stand-ins for
  `os`, `CryptoKit`, `Darwin` and `Compression`. A copy is in the project files next to this report
  (`linux-harness/`). It is not part of the branch.

## Findings, causes and changes

### 1. Every hit in a minified file kept its own copy of the line (`ede6ad8`)
`ProjectSearchEngine` built the preview from the hit's whole line. A minified file is one line, so 2,000 hits meant
2,000 copies of the file. `WorkspaceSearchEngine` also counted newlines from the start of its 64 K chunk for each hit.
Hits on one line now share one string, and lines are counted on from the previous hit.
A small bug went with it: previews from CRLF files kept their `\r\n`.

### 2. Swift usage counts parsed up to 600 files after every edit (`f61b53d`)
The count cache was keyed by the index generation, and every edit moves the generation. Counts from *other* files are
now kept until another file changes or this file declares something different (`SwiftFileModel.surfaceFingerprint`).
Searches also stopped pushing the buffer being edited out of the two-entry parse memo.

| Code vision after a body edit | p50 | p95 | Files parsed |
|---|---:|---:|---:|
| `SymbolIndex.swift`, before | 7,039 ms | 7,338 ms | 601 |
| `SymbolIndex.swift`, after | 3.2 ms | 4.5 ms | 1 |
| `IDELocalHistoryStore.swift`, before | 6,323 ms | 6,938 ms | 601 |
| `IDELocalHistoryStore.swift`, after | 9.7 ms | 11.0 ms | 1 |

Both files hit the 600-file limit because they declare common names. The first count after opening a file still costs
the full search.

### 3. Every agent step re-read all saved chats on the main thread (`fd8f42d`)
A chat saves at most every two seconds while the agent works. Each save refreshes the history list, and the list decoded
every conversation of the project. `SessionStore` now remembers each file's summary and checks the file's number,
size and time on every lookup, so another window's or the command line's writes are still seen.

### 4. The symbol index kept three structures per symbol (`b7c10e9`)
A trie, a set and a dictionary were updated symbol by symbol on each re-index. One array per document replaces them and
`Trie.swift` is gone; its behaviour tests moved to `SymbolIndexTests`.

| 10 documents, 5,000 words and 2,000 symbols each | Before p50 / p95 | After p50 / p95 |
|---|---:|---:|
| Memory kept | 62.8 MB | 17.5 MB |
| Re-index after an edit | 63.5 / 65.4 ms | 11.1 / 11.6 ms |
| Lookup `i` | 300 / 310 ms | 37.6 / 39.0 ms |
| Lookup `id12` | 28.7 / 29.8 ms | 17.9 / 18.5 ms |
| Lookup with no text | 9.2 / 11.4 ms | 10.8 / 15.0 ms |
| Exact name | 0.04 / 0.26 ms | 1.8 / 2.4 ms |

The last two rows are **slower**. Exact lookups answer a click or a hover, and 2 ms was judged a fair price.

### 5. Closed documents kept their text and tree (`b740492`)
Parse caches only let go when newer documents pushed old ones out. `LanguageParser.forget(_:)` and the same call on the
Swift and TypeScript caches now run on close. 40 Swift files opened and closed: 15.1 MB still held before, 0.8 MB after.
The tree-sitter half is covered by a test that needs a Mac.

### 6. TypeScript questions re-parsed imported files (`43c27c4`)
Closed files are answered from the index's own model, and the index no longer stores use lists nobody reads from it.
Completing a member of an imported class: 8.7 / 9.4 ms to 0.35 / 0.59 ms (p50 / p95). Index of 400 files: 23.3 MB to 13.7 MB.

### 7. Local history rewrote its whole index on every save (`d8edfb2`)
Events are now appended; the file is rewritten only when old events are pruned. A save with 2,000 events recorded:
19.8 / 24.5 ms to 1.6 / 2.2 ms (first round 16.2 / 17.1 to 0.9 / 1.3). LZFSE is replaced by a plain copy in this
measurement on both sides.

### 8. Large process input was moved forward after each write (`145c62c`)
The unsent rest was copied down after every pipe-sized write, which is quadratic. 32 MB to a child process: 572 ms to
45 ms, and 525 ms to 41 ms of CPU.

### 9. Source positions went through bridged strings (`37b935d`)
`SourceTextMap` read UTF-16 units through `NSString`. It now walks UTF-8 bytes. On a 202 KB Swift file, building it
went from 3.1 ms to 0.27 ms (10.0 to 0.24 ms with non-ASCII text), and 20,000 lookups from 11.6 to 1.5 ms (37 to 1.6 ms).
String bridging differs on macOS, so expect a smaller gain there. The whole parse and model step gains 5 to 15 percent.

### 10. Language server edits were never batched (`b3e755f`)
Each edit cancelled the previous wait, and a cancelled `Task.sleep` returns at once, so the batch went out immediately.
The first edit now starts the interval and later ones join it, and a full-text change sends waiting edits first.
Umbra uses its own sync path, so this only affects other hosts of the library.

### 11. External agent runs compared the project on the main thread (`8015eb7`)
Every two seconds up to 4,000 texts were compared with the start of the run. The scan was already in the background; the
comparison (16.6 ms here for 26 MB) now is too. Not compiled in the app.

## Tried and dropped

- **Interning syntax node names per grammar:** 2 to 4 percent of indexing CPU, inside the noise. Removed.
- **Re-reading only changed files in the agent scan:** 12 percent, because walking the tree dominates. Removed.
- **Run output buffering and capture trimming:** suspected copies did not show up when measured. Unchanged.

## Inspected, no change needed

Java usage counts (the stored reference graph already answers closed files), Java inspection and compiler diagnostics
caches, Umbra's language server sync, run console log, Git parsers and refresh queue, the checkpoint log, `JavaPathGlob`,
`SwiftPathGlob`, `FindRegexCache`, and the polling loops for database results, Docker, Gradle tests and the MCP router
(each stops with its view or run). DatabaseKit and HexKit internals were **not** examined in depth.

## Tests

- **Portable suite, debug, final code:** 3658 tests passed, 15 were skipped and 98 failed, in 384 classes; three
  classes also stopped the test process. Every one of those failures and stops also happens on `deef0de`: most need a
  JDK with `javac`, fixture jars or a macOS API. Three classes that ran out of time on `deef0de` (limit 120 s) finished
  here (limit 240 s), so they are not evidence of a speed-up.
- **AgentKit:** 956 tests on the changed version and 955 on `deef0de` (one new). The same five tests fail on both, from Linux
  differences in CRLF handling and one timing test. The MCP and web search test files do not compile on Linux and
  were left out.
- **Not run:** anything importing AppKit `Penumbra` or the `Umbra` app, except `IDELocalHistoryStoreTests`, which was
  compiled on its own.

New tests: `SourceTextMapTests`; three in `SwiftCodeVisionTests`; two in `IDELocalHistoryStoreTests`; and additions to
`InteractiveInputTests`, `SymbolIndexTests`, `IndexingServiceTests`, `JavaDocumentParseCacheTests`,
`TypeScriptIndexIncrementalTests`, `LSPWorkspaceSyncBridgeTests`, `ProjectSearchEngineTests`, `SessionStoreTests` and
`TreeSitterLanguageParserIncrementalTests` (Mac only).

## Remaining issues in this area

- `SwiftIndex` keeps 162 MB for 4,129 files, mostly a set of file URLs per identifier. Numbering the files would shrink
  it, but it touches every table and deserves its own change.
- A Git refresh starts four processes one after another and asks for ahead and behind counts of every branch. On a
  repository with many diverged branches the branch list could be skipped when no ref moved.
- An external agent run walks the project every two seconds (about 0.25 s of CPU here for 4,000 files). The project file
  watcher could trigger the walk instead.
- `adapter.refreshCachedDocuments` announces a change for every open document when tabs change, and
  `IDESwiftSupport.runIndexInspections` reads all open Swift documents on each save.

## For other threads

- **Reliability / workspace:** `PenumbraWorkbenchWorkspaceBridge.apply` makes the workspace hold one pane's documents.
  With split panes, switching panes appears to close the other pane's visible documents for every service (language
  server close and open, Java overlay, re-index). Keeping documents open in *any* pane would fix it. Source-level finding.
- **Reliability:** two windows on one project share a local history folder. Appending makes lost events rarer, but
  pruning still rewrites the file from one window's view.
- **Diagnostics owner:** `DuplicateSymbolDiagnosticProvider` treats indexed words and every use of an identifier as
  declarations, so languages that have not opted out can get false "Duplicate symbol" warnings.
- **TypeScript owner:** semantic tokens and structure for `.tsx` use the grammar without JSX.
- **Text editing:** `TimedUndoManager` already limits undo by groups and bytes. Nothing to recommend.
- **Visual:** the welcome screen's dot field redraws about 30 times a second while idle, and the terminal cursor
  timer runs for unfocused terminals.

## Integration risks

- `LanguageParser` gains `forget(_:)` with an empty default, so other conformers still compile.
- `Trie` was internal and is removed. A branch that still uses it, or edits `TrieTests`, will conflict.
- `SymbolIndex.search` breaks ties between equal names by position, then id, where the order used to be arbitrary.
- `IDESwiftSupport`, `IDETypeScriptSupport`, `IDEDocumentKinds`, `IDEWorkbenchLanguageParser` and `IDEAgentConversation`
  have small edits that may meet other branches.
- Local history files stay readable in both directions: the event format did not change.

## To verify on a Mac

1. Build both packages and run both suites with the display on.
2. `swift run -c release PerfHarness enter-session synthetic --lines 20000` and `120000`, here and on `deef0de`. No typing
   path was changed on purpose, so the numbers should match.
3. Open and close 50 files, then compare memory with the 180 MB the earlier soak ended on.
4. Search a project that holds a minified bundle.
5. Run an external agent and check that its live file list still updates.
