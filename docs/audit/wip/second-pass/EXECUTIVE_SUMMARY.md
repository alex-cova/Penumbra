# Umbra WIP: second-pass assessment (2026-12-09)

## Verdict: NOT MERGE READY

**Discarding or staging a symlink in Changes acts on the file it points to.** In a reproduction, discarding the
link erased uncommitted work in another file and left the link as it was. This comes from the uncommitted
changes (SP-01, P0).

## State of the work

Everything builds in Debug and Release. The library suite is green (6,539 passed, 30 skipped). The app suite has
one failure, which is a race in the test (3,751 passed, 106 skipped). Enter latency is unchanged against HEAD.

This pass checked an earlier audit in [`..`](../EXECUTIVE_SUMMARY.md) and changes several of its conclusions:

| First pass said | Second pass found |
| --- | --- |
| Swift debugger breakpoint regression | The test builds differently from the product. The change fixes launch for `/var` projects, but has two other breakpoint defects |
| Xcode failures lose their location | The test checks before the result file has been read |
| Editor performance counters regressed | The counters flip between two states on HEAD too |
| Both full suites red | The library suite passed; the fold mismatch did not recur |
| not found | Symlink data loss, terminal stdin hang, damaged-store overwrite, unreachable launch settings |

**Complete and verified by tests:** core editing, selection and undo, Java fixture intelligence, Git on ordinary
files, SQLite browsing and editing, deterministic ACP. **Looks complete and is not:** see
[`FEATURE_MATRIX.md`](FEATURE_MATRIX.md). **Absent:** AWS tooling, forges other than GitHub.

## Scores

These are engineering judgement from the evidence in these reports, not a measurement.

| Area | Weight | Score | Confidence | Basis |
| --- | ---: | ---: | --- | --- |
| Core editor | 20 | 80 | medium-high | Large green suite; one intermittent fold mismatch |
| Language intelligence | 20 | 70 | low-medium | Java strong on fixtures; other languages partial |
| Performance | 15 | 70 | medium | Enter and scroll stable; select-all 1.2 s at 120k; no frame or memory data |
| Architecture | 10 | 70 | low-medium | Clean package boundary; inconsistent path identity; very large workspace type |
| Build and test | 10 | 70 | high | Builds pass; one red test, one hidden failure, unreliable gate, no GUI gate |
| Developer tools | 10 | 55 | medium | P0 in Git, P1 in publish, debugger and test-run defects |
| UI/UX | 5 | unscored | none | Not observed |
| AI and agent | 5 | unscored | low | Deterministic tests only; not reviewed in this pass |
| Security and reliability | 5 | 45 | medium | Data loss, push destination, store overwrite |

**Weighted: 69 / 100 over the 90% of weight that is scored.** The score does not soften the verdict.

| Ready for | Answer |
| --- | --- |
| Internal development | Yes, but not for discard or stage on symlinks |
| Private alpha | After SP-01 to SP-05 |
| Public beta | No |
| Daily driver | No, until SP-01 is fixed; then insufficient evidence on recovery and long sessions |
| Stable commercial release | No |

## Top ten priorities

1. SP-01: symlink-safe Git paths.
2. SP-02: hold publish to the approved URL and commit.
3. SP-03: one breakpoint path mapping for launch and later changes.
4. SP-04: end of input for terminal-mode test runs.
5. SP-05: never overwrite a damaged exclusion store; report write failures.
6. SP-13: fix the one red test.
7. SP-06: remove the unconditional skip and fix what it hides.
8. SP-12: make the performance gate deterministic.
9. SP-07 and SP-14: measure diagnostics fan-out and buffer copies.
10. SP-10 and SP-11: GUI, accessibility, trust and teardown gates.

**Next milestone:** the uncommitted work committed in reviewable groups, SP-01 to SP-05 closed with the probes
as regression tests, and both suites green with no unconditional skip.

[Findings](FINDINGS.md) · [Roadmap](IMPLEMENTATION_ROADMAP.md) · [Verification](TEST_VERIFICATION.md) ·
[Performance](PERFORMANCE_AUDIT.md) · [Architecture](ARCHITECTURE_AUDIT.md) · [UI/UX](UI_UX_AUDIT.md) ·
[Repository](REPOSITORY_STATE.md) · [Evidence](EVIDENCE.md)
