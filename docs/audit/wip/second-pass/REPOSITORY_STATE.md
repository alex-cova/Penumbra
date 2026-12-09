# Repository state (second pass)

[`../REPOSITORY_STATE.md`](../REPOSITORY_STATE.md) was re-checked and stands: branch `development` at
`2bd98d9d`, 7 commits ahead of `origin/development`, nothing staged, 110 modified tracked files
(+10,033 / −1,537). Untracked: 12 paths in `git status`, counting `docs/audit/wip/` and one tools folder.

Corrections and additions:

- **Where the lines are.** About 6,200 of the 10,000 added lines are two verification files:
  `Umbra/Sources/Umbra/Audit/IDEAuditProbe.swift` and `audit/intellij/probe/run_probe.py`.
- **Committed against uncommitted.** SP-02 is in the committed publish work (`2bd98d9d`). SP-01, SP-03, SP-04,
  SP-05, SP-07, SP-14 and SP-18 come from uncommitted changes.
- **Test changes reviewed.** One unconditional `XCTSkip` added (SP-06). One debugger test removed together with
  the behaviour it covered (Gradle attach console note). `InlineCompletionTests` expectations follow a changed
  accept-line behaviour, and one layout-restored assertion was replaced by a weaker "ghost is nil" check.
  `IDESwiftRunProviderTests` drops an assertion that test files cannot be debugged, which the WIP makes untrue.
