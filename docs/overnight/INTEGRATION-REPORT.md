# Overnight integration report

24 December 2026. Branch `overnight/integration`, worktree `~/Developer/Penumbra-integration` on Alex's Mac.
Baseline `deef0de`. Verified head `2ae5463d`; the commit after it only adds this report.
Nothing was pushed, published, released or merged into another branch.

## Recommendation

**Ready to merge into `development` after a short check by hand. Not ready to release yet.**

- Both packages build. No test fails that did not already fail on the baseline. Typing and scrolling speed are unchanged.
- Before merging, spend a few minutes on what no test could cover: see [Check by hand](#check-by-hand).
- Before a release, repair and gate CI (IR-03), decide on the GitHub client ID (IR-02), and install and update the signed
  app once. IR numbers refer to the [independent review](10-independent-review/REPORT.md).

## Branches integrated

All eleven. No assignment was missing or left unfinished. All start from `deef0de`. Merged in this order, each with
`--no-ff`, so any one can be found or reverted by its merge commit.

| Branch | Tip | Commits | Files | Merge |
|---|---|---|---|---|
| Independent review (documents only) | `157285f` | 1 | 6 | `a46f554` |
| Untrusted repositories (security fix) | `0d1d2c4` | 3 | 20 | `2de0c7d` |
| Regression prevention (tests) | `55ce120` | 20 | 74 | `b287ce0` |
| Reliability | `0cd62ca` | 17 | 64 | `cf8bdc6` |
| Code hygiene | `43b4585` | 8 | 221 | `cf4a819` |
| Performance and memory | `3fb48ad` | 12 | 48 | `d28fc43` |
| SwiftUI architecture | `e665e64` | 7 | 65 | `69d3b86` |
| Product experience | `36cdb59` | 10 | 147 | `1b97bbf` |
| Keyboard and accessibility | `1cc3dec` | 17 | 148 | `3ad908d` |
| Visual craftsmanship | `479c8b3` | 9 | 105 | `16fa148` |
| Text editing | `cd50df3` | 21 | 43 | `b7fa572`, `3b2c6d1` |

**One departure from the plan.** The Mac was in use by the text editing work, so the batches were merged first and tested
together, not one by one. Between merges only source review, a syntax check and the repository's own scripts ran.

**Review coverage.** Every branch's diff was reviewed, but not every line. About half of the Java changes in code hygiene
were read. In reliability, the PostgreSQL and SQL editing parts, the language server host and part of the file operations
were not. The regression branch was read from its report and by scanning for removed or weakened assertions.

## Accepted

- **Security:** an untrusted repository can no longer run its own filters, hooks or signing program through Git.
- **Reliability:** saving, reloading, session files, dropped database connections, terminal shutdown and Git interruption.
- **Text editing:** carets, undo steps, indentation and word selection. Three changes are easy to notice: Tab fills with
  spaces in files indented with spaces, double-click and ⌘D select whole `snake_case` names, and Surround With keeps
  the indentation.
- **Performance:** Find in Files on minified files, Swift usage counts, chat history and symbol index memory. One trade-off:
  an exact symbol lookup went from 0.04 to 1.8 ms (measured by that branch), for a much smaller index.
- **SwiftUI, keyboard, wording, visuals, tests, dead code:** as in each branch's report.

## Rejected or revised

No branch was rejected as a whole.

| Change | Decision |
|---|---|
| Regression branch's version of `IDEGitTrustRunnerTests`, and its trial Git trust fix | Not used. The security branch has the real fix and stronger tests |
| Regression branch's trial SQLite fix | Not applied as it was. Reliability had solved most of it; the rest was added on top of that design |
| Visual branch's hand-typed shortcuts and suggestion list accessibility trait | Dropped for the keyboard and product versions, which read the current keymap |
| Hygiene's removal of `touchModified()` | Reverted: DiagramKit needs it |
| Performance's `forget` call for closed documents | Corrected. It reached an empty default, so nothing was released |
| Several palette titles, "Select In…" listed twice | Unified on the menu's wording, one entry each |

## Conflicts resolved

- **Text:** `IDEGitTrustRunnerTests`, `SwiftAnalysis`, `TypeScriptAnalysis`, `IDEAgentController+Worktree`, `IDEGitMenu`,
  `IDEAgentSuggestionList`, `IDEFirstRunGuideView`, `IDEEmptyEditorView`, `IDEToolWindows`, `IDEWelcomeView`.
- **Meaning:** palette commands and tooltips now take their shortcut and name from the menu command. Tests that asserted
  the old behaviour were changed only where a branch changed it on purpose; the commits say which.

## Fixed during integration

| Item | Commit |
|---|---|
| Cancelling or closing a SQLite statement could be lost, or was reported as misuse (D-1 to D-4) | `e85403e` |
| Deleted files were never recorded in Local History (D-5, IR-05) | `ec76f70` |
| A collapsed diff hid context below a removal at the top (D-7) | `5337f0a` |
| A failed save of the inspection profile was silent (IR-09) | `96ac7ac` |
| "Check for Updates…" could stay disabled (IR-08, suspected; not seen in a signed app) | `9b10d3e` |
| Requirements did not mention Apple silicon; README errors (IR-07) | `2facf84` |
| The terminal could stay drawn over the editor after Terminal mode. Baseline 6 of 12 tries, before the fix 5 of 12, after 0 of 12. No automated test | `2ae5463d` |
| Four compile errors, six new test failures, one new warning | `3b2c6d1..2ae5463d` |

## Test results

Run on an M1 Pro. Umbra needs `--build-system native` there because the Metal Toolchain is missing.

| Suite | Commit | Run | Skipped | Failing |
|---|---|---|---|---|
| Libraries | `d79817b8` | 7,019 + 20 Swift Testing | 33 | 0 |
| Umbra | `2ae5463d` | 4,907 + 114 Swift Testing | 142 | 2 |
| DatabaseKit | `d79817b8` or earlier | 302 | 81 | 0 |
| AgentKit | same | 1,046 | 23 | 0 |
| GitIntelligence, SubprocessKit | same | 8, 61 | 0 | 0 |

The library suite was not repeated on the last two commits, which touch only the app and its audit script.

Both Umbra failures also happen on the baseline and come from that Mac:

- `EditingEndToEndTests.test3BADragPastTheRightEdgeScrollsWhileHeld`: a saved word wrap preference.
- `IDEAgentProviderTests.testAModelWithAnUnsupportedQuantizationIsNotOffered`: `mlx.metallib` is missing.

The text editing branch alone had 6,989 library and 4,839 app tests, with the same two failures.

**Compiler warnings.** The integration added one, now fixed. The library package has 49, all on older lines and matching the
baseline per file (41 of them in `BlockCommentTests`). DatabaseKit has 1 older one. AgentKit has 4 older ones and 2 inside
macros that were not traced.

## Performance

`PerfHarness enter-session`, release, four alternating rounds, `deef0de` against `d79817b8`. Median in ms.

| | 20,000 lines | 120,000 lines |
|---|---|---|
| Enter, top | 1.92 → 1.90 | 1.96 → 1.98 |
| Enter, middle | 2.44 → 2.49 | 2.50 → 2.53 |
| Enter, end | 2.55 → 2.58 | 2.68 → 2.72 |
| Scroll a page | 6.04 → 6.02 | 6.16 → 6.12 |
| Scroll a step | 4.06 → 4.07 | 4.06 → 4.06 |
| Select all | 57.5 → 45.2 | 295.6 → 297.2 |

No regression. Only two figures differed by more than 10 percent, both at 20,000 lines: select all, and the 95th percentile
of Enter with markers at the top (3.43 → 4.57). In six more rounds both builds covered similar ranges, so both are noise.
Line handles are the same in both builds.

`perf-gate.py`: both builds stay within every absolute budget. The comparison with the baseline failed in one of two rounds,
on two counters that the baseline itself also reached in the other round.

The memory and Find in Files gains were measured by their own branch, not again here.

## Visual and workflow verification

The app ran in isolated profiles with throwaway projects. Alex's own settings were compared before and after: unchanged.

**Checked by the app's own probe:** open, edit with several carets, undo and redo, save, reload after an outside change,
keeping both versions on a conflict, crash recovery and session restore after a forced kill, find and replace, replace across files, palette and
Search Everywhere, terminal splits and shells that survive hiding and mode changes, and the main Git actions. Idle CPU with a
terminal open was 0.88 percent; there is no baseline figure.

**Looked at as pictures, dark and light:** welcome page, workspace, sidebars, panels, palettes, find, 14 settings pages, New
Project. Conflict banner and split terminals in dark only. At normal window sizes no
clipped or unreadable text was found. At the smallest window with the agent open, the bottom panel's toolbar and the commit
details are cut on the right (known as R-07), and long names in the Explorer end at the edge without an ellipsis. The app draws these
pictures itself: they are not screen captures, most were viewed at reduced size, and they were not compared with the baseline.

Twelve of the pictures are in the project files under `overnight/integration/shots/`.

### Check by hand

Nobody has used the merged app with a real mouse and keyboard. In order of value:

1. Type with accents and with a Japanese or Chinese input method.
2. Tab, ⌘D, double-click and Surround With in a file you know.
3. Quit normally with unsaved tabs, then reopen.
4. Let the agent edit the open file while you type in its chat: the caret should stay in the chat.
5. AI, Git and Terminal modes, and the notifications panel. The pictures did not show their contents.
6. VoiceOver in the Explorer, Changes and Test Results.

## Remaining defects

| Item | Note |
|---|---|
| IR-02: the released app has no GitHub client ID | Needs Alex: configure the release, or hide the feature |
| IR-03: CI red, and releases not gated on it | The crash in the tests is fixed. CI has not run on this branch, and its configuration was not changed |
| The palette's search field sometimes gets no keyboard focus | Seen in the automated palette test on both builds. Cause not found |
| R-01: some edits are dropped during input method composition | Older, still open |
| R-07: at the smallest window with the agent open, the bottom panel is cut on the right | Older, still open |
| Two files opened quickly can finish out of order; a workspace edit that fails half way is not rolled back | From the reliability report |

Smaller items are in each branch's report.

Not tested: live PostgreSQL, MySQL and MongoDB servers on the merged code, AI chat with a real model, GitHub sign-in, and the
signed app with its updater. The skip for one DatabaseKit test in `editor-ci.yml` should no longer be needed.

## How to take it

`development` was at `776866ea`. That is an ancestor of the baseline, which is 9 commits newer (the 1.7.10 and 1.7.11 releases
and the fixes in them). So this, run on `development`, brings in those commits as well, without conflicts:

```bash
git merge --ff-only overnight/integration
```

A copy of the branch is in the project files as `overnight/integration/integration-final.bundle`.
