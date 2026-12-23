# Implementation log

Newest last. On `development`, starting from `776866ea`.

## 2026-12-23
- Baseline suites and a release build of the starting commit run from a snapshot outside the repository, so edits here do not disturb them.
- Gallery probe: `IDEAuditProbe+Gallery.swift`, `polish-gallery` in `run_probe.py` (only on request).
- Written, not yet compiled or tested: F-03, F-04 (first sweep, 193 sites), F-07, F-08, F-15, F-16.
- The `Agent/` sweep and transcript export followed once the baseline app suite had ended.
- GUI session 1 (starting commit): 119 photographs. UI-01 to UI-15 come from them.
- Fixed from the photographs: Welcome colours, shortcut names, Replace, bottom panel at the smallest size, popovers across modes, Hex settings, copy, contrast.
- Added: Match System, Increase Contrast in the interface, accessibility labels and actions, Page Up/Down inside wrapped paragraphs.
- Fixed: analysis server exit, record inspection, Local History writes, section order in Search Everywhere.
- GUI session 2: 121 photographs, 0 failed steps. The release build uses its own folder (`UMBRA_AUDIT_BUILD_PATH`), because `Umbra/.build-audit` holds
  dependency checkouts edited on 16 December (BSON, Sparkle, swift-transformers) that no longer compile. That folder was left as it is.
- `check-design-tokens.sh` now covers 27 more folders and rejects system colours and text styles in every folder except PhotoEditor.
- Added `polish-soak` to the probe: tabs, project switches and terminal output with the memory after each.
- The soak found F-21, F-22 and F-23; all three are fixed and measured again.
- Final performance comparison, with the order swapped: no measurable difference.
- GUI session 3: 121 photographs, 0 failed steps, from a release build with every fix.
- Diff review: closing a Java file dropped its project-wide findings (my change). Fixed with a test, then both full suites were run.
- App suite: one failure, F-24, traced to the test and fixed. Agent UI tests could not start: macOS wants a password for Automation Mode.
- `Umbra/.build-audit` and `Umbra/.build-tsan`, with the damaged dependency copies, were deleted. The next build into them downloads clean ones.
