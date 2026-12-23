# Findings register

Status: open, fixed (code written, verification pending), verified (tests or measurement passed), won't fix. UI findings that need the running app are in `02`; performance numbers are in `04`.

| ID | Pri | Domain | Finding and evidence | Impact | Status |
|---|---|---|---|---|---|
| F-01 | P1 | Editor | Mid-file Enter and page scroll over budget in the numbers recorded 2026-12-10 | Typing delay | not reproduced on this Mac, see `04` |
| F-02 | P1 | Appearance | No code follows the macOS light/dark setting | Theme must be switched by hand | fixed: Match System, off by default. `IDEMatchSystemAppearanceTests` |
| F-03 | P1 | Consoles | Run, Project, Debug and source-control diff set colours once. The HTTP console already followed the theme | Unreadable text after a theme switch | fixed |
| F-04 | P2 | Design system | Status and secondary text used system colours and fonts, most of it in Database. Most other raw colours are `PaletteIcon.Tint`, which is one named palette and stays | Text ignores theme and UI font | fixed; larger feature folders still have fixed sizes |
| F-05 | P2 | Accessibility | Increase Contrast read only by `IDEEditorTheme` | Setting has no effect on the chrome | fixed: the interface follows it too |
| F-06 | P2 | Accessibility | Tap-only rows and unlabelled icons | Not reachable by keyboard or VoiceOver | fixed for the rows found; smaller than recorded |
| F-07 | P2 | Data safety | Breakpoints, bookmarks and data sources: an unreadable file was treated as empty and overwritten by the next change (every project's entries). HTTP benchmark and transcript exports hid write errors. Coverage XML export deleted the existing file before copying | Silent data loss | fixed |
| F-08 | P2 | Tests | `bddb4f5a` fixed two bugs without tests | Regressions unseen | verified |
| F-09 | P2 | Editor | IME-time edits, Page Up/Down in wrapped lines, paste re-indent | Editing surprises | Page Up/Down fixed and tested; IME-time edits and paste re-indent open |
| F-10 | P2 | Shell | Leftovers of `PREMIUM_UX_PLAN.md` | Mixed | fixed: UI-15 to UI-17. The combined unsaved-files prompt is open |
| F-11 | P2 | Editor | `.editorconfig` `charset` on open and `max_line_length` ignored | Wrong text for some files | closed: already implemented (`WorkbenchDocument`, `IDEPreferences`) |
| F-12 | P2 | Agent | `IDEAgentConversation.swift` mixes 15 concerns in 4,624 lines | Hard to change safely | not done: a split would open about 150 private members. See `09` |
| F-13 | P3 | Hygiene | Test-only `LLDBDAPSpike` ships in the app; stray `NSLog`/`print` | Noise | fixed |
| F-14 | ? | Shell | Oversized JDK label, uneven Changes rows, in old screenshots | Unpolished | JDK label fixed |
| F-15 | P2 | Profiler | `NSAlert` outside `IDEAlert`: `check-modal-alerts.sh` failed at the starting commit | CI check red | verified |
| F-16 | P2 | Themes | Contrast on the editor background: conflict names 1.8:1 in ReSharper Day; modified 2.9:1 and added 3.3:1 in Umbra Light | Hard-to-read file names in light themes | fixed |
| F-17 | P1 | Java analysis | Requests still waiting when the analysis server exited were lost or resumed twice | Checks that never end | fixed, `JavaAnalysisServerClientExitTests` |
| F-18 | P2 | Java analysis | Records reported as missing `equals`, `hashCode` and `toString` | False errors | fixed, `JavaUnimplementedAbstractMethodTests` |
| F-19 | P2 | Local History | A revision whose text could not be written was still listed, and could not be opened. Trimming recounted every event for each one removed | History that looks safe but is not | fixed, `IDELocalHistoryStoreTests` |
| F-20 | P3 | Concurrency | A script screened the app's `@unchecked Sendable` classes for changing state with no lock or queue in the class: 7 found, all 7 read. Six are safe by how they are used (a condition, an event loop, a semaphore, the main actor, a weak reference set once, a flag set before it is read). `IDEEditorTheme` relies on main-thread use. The locking inside the others was not reviewed | None seen | screened, not a full review |
| F-21 | P1 | Java index | Opening, editing or closing any Java file re-read the declarations of every open file. Found by the soak: 40 large files | A core busy for over two minutes and 644 MB held after closing every tab | fixed, `JavaOverlayElidedTests`; measured in `04` |
| F-22 | P2 | Java inspections | A closed file's queued and running checks went on. The previous/next sibling lookup listed every member for each member | CPU use after closing tabs, quadratic in file size | fixed, `JavaResolutionReadinessTests`, `SyntaxNodeChildrenTests`. My first version also dropped the project-wide findings, so a reopened file lost them until the next save; found in the diff review, fixed, `JavaProjectInspectorTests` |
| F-23 | P1 | Child processes | Every finished child kept its job, its 64 KB read buffers and its captured output: the readers' callbacks and the job held each other. The code dates from October | Memory grows with every Git, Gradle or tool run | fixed, `testAFinishedJobIsReleased` fails without the fix in all 5 cases |
| F-24 | P3 | Tests | `testCherryPickingOntoAnotherBranchChecksItOutFirst` waited for the picked commit at the top of the list. Git dates commits to the second and lists `m1` first when both share one | A failure now and then | fixed: waits for both `f1` commits. Forcing the shared second fails the old condition and passes the new one |

## Root causes and solutions

- **F-03:** `updateNSView` compared run, font and size, not the scheme. The coordinators now recolour the text attributes in place (`IDEConsoleAppearance`), which keeps selection and scroll position. Tests: `IDEConsoleAppearanceTests`.
- **F-07:** each store had its own `try?` load and save. `IDEStoreFile` now holds the rule `IDEExcludedFolderStore` already had: set a damaged file aside, report a failed save once. Tests: `IDEStoreFileTests`, and the unchanged `IDEExcludedFoldersTests`.
- **F-04, F-16:** new `success` and `warning` tokens in all four schemes, chosen by measured contrast.
