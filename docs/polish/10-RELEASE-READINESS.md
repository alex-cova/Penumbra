# Release readiness

## Recommendation: PRIVATE BETA
No open P0 or P1 is known, the automated suites pass apart from the exceptions in `08`, and editing is well within budget. A public beta should wait for:

1. The 20 agent UI tests, which need a password on this Mac to run.
2. A signed, notarized build installed and updated on a clean Mac.
3. Someone using VoiceOver and a real input method (R-01 drops an edit during composition).
4. A slower Mac: every number here comes from an M5 Max.
5. Real use for a while. The soak found an old leak and two old CPU problems that no test had caught.

## Findings
| Priority | Fixed | Partly | Not done | Not reproduced, already done or only screened |
|---|---:|---:|---:|---:|
| P0 | 0 | | | |
| P1 | 7 | | | 1 (F-01) |
| P2 | 18 | 2 (F-09, F-10) | 1 (F-12) | 1 (F-11) |
| P3 and unranked | 8 | | | 1 (F-20) |

Two more (UI-03, UI-06) were not defects.

## Scores
Judgements, not measurements. 10: nothing known to improve. 8: solid, small gaps. 6: usable, clear gaps. 4: users would notice often.

| Area | Score | Evidence | What holds it back |
|---|---:|---|---|
| Visual consistency | 8 | Token check over most folders; photographs in both appearances | Large feature folders keep some fixed sizes |
| Interaction quality | 7 | 17 UI findings, 15 fixed, 2 not defects | Workflows not driven end to end; R-02 |
| Text editing | 8 | Library suite; Enter 1.1 ms in 20,000 lines | R-01, R-05 |
| Native macOS integration | 7 | Match System, Increase Contrast, native menus and alerts | Several displays and input methods unverified |
| Performance | 8 | `04`: within every budget | One fast Mac; startup not measured |
| Memory efficiency | 7 | Soak ends at 178 MB | Long chats and window churn not measured |
| Reliability | 7 | Data-loss and leak fixes, each with a test | Soak ran once per build, for minutes |
| Accessibility | 6 | Labels, actions and contrast added | **VoiceOver unverified** |
| Maintainability | 6 | Shared store file, console colours, change strip | R-03, several very large files |
| Architecture | 8 | Libraries stay free of the app; one place starts processes | R-09 |
| Test coverage | 8 | About 11,600 library and app tests | Agent UI tests not run; no live providers |
| Overall maturity | 7 | The above | Signing, notarization and updating **unverified** |
